# frozen_string_literal: true

require 'dry/monads'
require_relative 'errors'
require_relative 'idempotency/stores/nats_kv'

module Rubyists
  module Leopard
    # Middleware guarding handler side effects against duplicate deliveries and post-crash redeliveries.
    #
    # Defaults to {Idempotency::Stores::NatsKv} and accepts any custom store implementing
    # `#claim`, `#complete`, `#release`, and `#takeover`.
    class IdempotencyMiddleware
      include Dry::Monads[:result]

      # Default lease duration in seconds before an `in_progress` claim is eligible for takeover.
      DEFAULT_LEASE_TTL = 30

      # Supported policies when a message has no extractable idempotency key.
      MISSING_KEY_POLICIES = %i[reject passthrough].freeze

      # Builds an idempotency middleware instance for Leopard's middleware stack.
      #
      # @param app [#call] Next application in the middleware stack.
      # @param options [Hash] Configuration options (accepted as positional hash from `use` or keyword arguments).
      # @param kwargs [Hash] Additional keyword options merged over `options`.
      # @option options [Object, nil] :store Custom store adapter (defaults to {Idempotency::Stores::NatsKv}).
      # @option options [Object, nil] :jetstream Explicit `NATS::JetStream` client (defaults to `wrapper.raw.nc.jetstream`).
      # @option options [String] :bucket ('leopard_idempotency') NATS KV bucket name for the default store.
      # @option options [Numeric] :ttl (86_400) NATS KV bucket TTL in seconds.
      # @option options [Hash] :bucket_options ({}) Additional options for `create_key_value`.
      # @option options [Numeric] :lease_ttl (30) Seconds before an `in_progress` claim becomes stale.
      # @option options [#call, nil] :key Custom key extractor accepting `wrapper`.
      # @option options [Symbol] :on_missing_key (:reject) Behavior when no key is found (`:reject` or `:passthrough`).
      # @option options [#call] :clock Callable returning current epoch seconds (injectable for tests).
      #
      # @return [void]
      # @raise [ConfigurationError] If `:on_missing_key` or `:lease_ttl` is invalid.
      def initialize(app, options = {}, **kwargs)
        opts = options.merge(kwargs)
        @app = app
        @store = opts[:store]
        @jetstream = opts[:jetstream]
        @store_options = extract_store_options(opts)
        @lease_ttl = validate_lease_ttl!(opts.fetch(:lease_ttl, DEFAULT_LEASE_TTL))
        @key_extractor = opts[:key]
        @on_missing_key = validate_missing_key_policy!(opts.fetch(:on_missing_key, :reject))
        @clock = opts.fetch(:clock, -> { Time.now.to_f })
      end

      # Executes the wrapped handler at most once per idempotency key.
      #
      # @param wrapper [MessageWrapper] Wrapped inbound NATS message.
      #
      # @return [Dry::Monads::Result] Handler result, cached `Success`, or `Failure` on conflict/missing key.
      def call(wrapper)
        idempotency_key = extract_key(wrapper)
        return handle_missing_key(wrapper) if blank_key?(idempotency_key)

        store = resolve_store(wrapper)
        status, payload = store.claim(idempotency_key, in_progress_record)
        return execute_owned(store, idempotency_key, payload, wrapper) if status == :claimed

        handle_existing(store, idempotency_key, payload, wrapper)
      end

      private

      # Extracts the idempotency key via custom proc, `Nats-Msg-Id`, or JetStream stream sequence.
      #
      # @param wrapper [MessageWrapper] Wrapped inbound NATS message.
      #
      # @return [String, nil] Extracted idempotency key, or `nil` when absent.
      def extract_key(wrapper)
        return @key_extractor.call(wrapper) if @key_extractor

        wrapper.msg_id || stream_sequence_key(wrapper)
      end

      # Derives a fallback key from JetStream stream name and stream sequence when `Nats-Msg-Id` is absent.
      #
      # @param wrapper [MessageWrapper] Wrapped inbound NATS message.
      #
      # @return [String, nil] `"<stream>:<seq>"` for JetStream messages, or `nil` otherwise.
      def stream_sequence_key(wrapper)
        meta = wrapper.metadata
        return nil unless meta&.stream && meta.respond_to?(:sequence) && meta.sequence

        "#{meta.stream}:#{meta.sequence.stream}"
      end

      # Reports whether an extracted idempotency key is missing or blank.
      #
      # @param key [Object] Extracted key candidate.
      #
      # @return [Boolean] `true` when `nil` or blank string.
      def blank_key?(key)
        key.nil? || key.to_s.strip.empty?
      end

      # Applies the configured missing-key policy.
      #
      # @param wrapper [MessageWrapper] Wrapped inbound NATS message.
      #
      # @return [Dry::Monads::Result] Delegated handler result or `Failure`.
      def handle_missing_key(wrapper)
        return @app.call(wrapper) if @on_missing_key == :passthrough

        Failure(error: 'missing idempotency key')
      end

      # Returns the configured store or builds a default {Idempotency::Stores::NatsKv} from the message's client.
      #
      # @param wrapper [MessageWrapper] Wrapped inbound NATS message.
      #
      # @return [Object] Store adapter responding to `#claim`, `#complete`, `#release`, `#takeover`.
      # @raise [ConfigurationError] If no store or JetStream client is available.
      def resolve_store(wrapper)
        return @store if @store

        js = @jetstream || message_jetstream(wrapper)
        raise ConfigurationError, 'IdempotencyMiddleware requires a :store or JetStream-capable NATS connection' unless js

        Idempotency::Stores::NatsKv.new(jetstream: js, **@store_options)
      end

      # Extracts NATS KV default store options from middleware configuration.
      #
      # @param options [Hash] Middleware options hash.
      #
      # @return [Hash] Options forwarded to {Idempotency::Stores::NatsKv}.
      def extract_store_options(options)
        {
          bucket: options.fetch(:bucket, Idempotency::Stores::NatsKv::DEFAULT_BUCKET),
          ttl: options.fetch(:ttl, Idempotency::Stores::NatsKv::DEFAULT_TTL),
          bucket_options: options.fetch(:bucket_options, {}),
        }
      end

      # Resolves the JetStream context from the underlying NATS message connection when present.
      #
      # @param wrapper [MessageWrapper] Wrapped inbound NATS message.
      #
      # @return [Object, nil] `NATS::JetStream` context, or `nil` if unavailable.
      def message_jetstream(wrapper)
        raw = wrapper.raw
        raw.nc.jetstream if raw.respond_to?(:nc) && raw.nc.respond_to?(:jetstream)
      end

      # Handles a delivery whose key already exists in the idempotency store.
      #
      # @param store [Object] Active idempotency store.
      # @param key [String] Idempotency key.
      # @param existing [Hash] Existing record hash (`{ value:, token: }`).
      # @param wrapper [MessageWrapper] Wrapped inbound NATS message.
      #
      # @return [Dry::Monads::Result] Cached `Success`, takeover result, or `Failure(:in_progress)`.
      def handle_existing(store, key, existing, wrapper)
        record = existing[:value]
        return Success(record['result']) if record['status'] == 'completed'
        return Failure(:in_progress) unless stale_lease?(record)

        attempt_takeover(store, key, existing[:token], wrapper)
      end

      # Attempts atomic CAS takeover of an expired `in_progress` claim.
      #
      # @param store [Object] Active idempotency store.
      # @param key [String] Idempotency key.
      # @param token [Object] Stale claim's CAS token.
      # @param wrapper [MessageWrapper] Wrapped inbound NATS message.
      #
      # @return [Dry::Monads::Result] Executed result on takeover win, or `Failure(:in_progress)` on conflict.
      def attempt_takeover(store, key, token, wrapper)
        status, payload = store.takeover(key, in_progress_record, token:)
        return execute_owned(store, key, payload, wrapper) if status == :claimed

        Failure(:in_progress)
      end

      # Runs the downstream handler under an owned claim and commits or releases based on outcome.
      #
      # @param store [Object] Active idempotency store.
      # @param key [String] Idempotency key.
      # @param token [Object] Claim CAS token.
      # @param wrapper [MessageWrapper] Wrapped inbound NATS message.
      #
      # @return [Dry::Monads::Result] Downstream result monad.
      def execute_owned(store, key, token, wrapper)
        result = @app.call(wrapper)
        settle_claim(store, key, token, result)
        result
      rescue StandardError
        store.release(key, token:)
        raise
      end

      # Marks the claim completed on `Success` or releases it on `Failure`.
      #
      # @param store [Object] Active idempotency store.
      # @param key [String] Idempotency key.
      # @param token [Object] Claim CAS token.
      # @param result [Dry::Monads::Result] Downstream result monad.
      #
      # @return [void]
      def settle_claim(store, key, token, result)
        return store.complete(key, completed_record(result.value!), token:) if result.is_a?(Dry::Monads::Success)

        store.release(key, token:)
      end

      # Reports whether an `in_progress` record's lease has expired.
      #
      # @param record [Hash] Stored record payload.
      #
      # @return [Boolean] `true` when the lease timestamp has elapsed.
      def stale_lease?(record)
        @clock.call >= record['expires_at'].to_f
      end

      # Builds an `in_progress` claim payload with a lease expiration timestamp.
      #
      # @return [Hash] Claim payload for storage.
      def in_progress_record
        now = @clock.call
        { 'status' => 'in_progress', 'claimed_at' => now, 'expires_at' => now + @lease_ttl }
      end

      # Builds a `completed` record payload carrying the handler result for optional replay.
      #
      # @param value [Object] Handler `Success` payload.
      #
      # @return [Hash] Completed record payload.
      def completed_record(value)
        { 'status' => 'completed', 'completed_at' => @clock.call, 'result' => value }
      end

      # Validates the configured missing-key policy.
      #
      # @param policy [Symbol, String] Candidate policy value.
      #
      # @return [Symbol] Canonical policy symbol.
      # @raise [ConfigurationError] If the policy is unsupported.
      def validate_missing_key_policy!(policy)
        sym = policy.respond_to?(:to_sym) ? policy.to_sym : nil
        return sym if MISSING_KEY_POLICIES.include?(sym)

        raise ConfigurationError, "Invalid on_missing_key policy: #{policy.inspect}"
      end

      # Validates the configured lease TTL.
      #
      # @param ttl [Object] Candidate lease TTL in seconds.
      #
      # @return [Float] Positive lease TTL in seconds.
      # @raise [ConfigurationError] If the TTL is not a positive number.
      def validate_lease_ttl!(ttl)
        return ttl.to_f if ttl.is_a?(Numeric) && ttl.positive?

        raise ConfigurationError, "Invalid lease_ttl: #{ttl.inspect}. Expected a positive number."
      end
    end
  end
end
