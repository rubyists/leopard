# frozen_string_literal: true

require 'dry/monads'
require_relative 'errors'
require_relative 'idempotency/stores/nats_kv'
require_relative 'nats_jetstream_endpoint'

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
      # @return [void]
      # @raise [ConfigurationError] If `:on_missing_key` or `:lease_ttl` is invalid.
      def initialize(app, options = {}, **kwargs)
        @app = app
        @opts = options.merge(kwargs)
        @store = @opts[:store]
        @lease_ttl = validate_lease_ttl!(@opts.fetch(:lease_ttl, DEFAULT_LEASE_TTL))
        @on_missing_key = validate_missing_key_policy!(@opts.fetch(:on_missing_key, :reject))
        @clock = @opts.fetch(:clock, -> { Time.now.to_f })
      end

      # Executes the wrapped handler at most once per namespaced idempotency key.
      #
      # Transient storage failures return `Failure` (triggering JetStream `nak`/retry) rather than `term`.
      #
      # @param wrapper [MessageWrapper] Wrapped inbound NATS message.
      #
      # @return [Dry::Monads::Result] Handler result, cached `Success`, or `Failure` on conflict/store error.
      def call(wrapper)
        key = extract_key(wrapper)
        return handle_missing_key(wrapper) if blank?(key)

        process_with_store(resolve_store(wrapper), key, wrapper)
      rescue StandardError => e
        raise unless retryable_store_error?(e)

        Failure(error: 'idempotency store error', exception: e)
      end

      private

      # Claims or inspects `key` in `store` and dispatches accordingly.
      #
      # @param store [Object] Active idempotency store.
      # @param key [String] Namespaced idempotency key.
      # @param wrapper [MessageWrapper] Wrapped inbound NATS message.
      #
      # @return [Dry::Monads::Result]
      def process_with_store(store, key, wrapper)
        status, payload = store.claim(key, in_progress_record)
        return execute_owned(store, key, payload, wrapper) if status == :claimed

        handle_existing(store, key, payload, wrapper)
      end

      # Extracts and namespaces the idempotency key via custom proc, `Nats-Msg-Id`, or JetStream sequence.
      #
      # @param wrapper [MessageWrapper] Wrapped inbound NATS message.
      #
      # @return [String, nil] Namespaced idempotency key, or `nil` when absent.
      def extract_key(wrapper)
        extractor = @opts[:key]
        raw_key = extractor ? extractor.call(wrapper) : (wrapper.msg_id || stream_sequence_key(wrapper))
        return nil if blank?(raw_key)

        prefix = resolved_namespace(wrapper)
        prefix ? "#{prefix}/#{raw_key}" : raw_key.to_s
      end

      # Resolves the key namespace so independent fan-out consumers never collide while default-durable
      # JetStream endpoints share the subject namespace with Service API listeners during live cutovers.
      #
      # Listeners using a custom JetStream `durable:` during an overlapping Service API cutover should pass
      # an explicit shared `namespace:`.
      #
      # @param wrapper [MessageWrapper] Wrapped inbound NATS message.
      #
      # @return [String, nil] Namespace prefix, or `nil` when unavailable.
      def resolved_namespace(wrapper)
        return @opts[:namespace].to_s unless blank?(@opts[:namespace])

        consumer = wrapper.metadata.respond_to?(:consumer) ? wrapper.metadata.consumer : nil
        subject = wrapper.raw.respond_to?(:subject) ? wrapper.raw.subject : nil
        candidate = subject_scoped_consumer?(consumer, subject) ? subject : consumer
        blank?(candidate) ? nil : candidate.to_s
      end

      # Reports whether the namespace should use `subject` (Service API or Leopard's auto-derived durable).
      #
      # @param consumer [String, nil] JetStream consumer durable name, when present.
      # @param subject [String, nil] Message NATS subject.
      #
      # @return [Boolean]
      def subject_scoped_consumer?(consumer, subject)
        return true if blank?(consumer)
        return false if blank?(subject)

        consumer == NatsJetstreamEndpoint.derive_durable_name(subject)
      rescue ConfigurationError
        false
      end

      # Derives a fallback key from JetStream stream name and stream sequence when `Nats-Msg-Id` is absent.
      #
      # @param wrapper [MessageWrapper] Wrapped inbound NATS message.
      #
      # @return [String, nil]
      def stream_sequence_key(wrapper)
        meta = wrapper.metadata
        return nil unless meta&.stream && meta.respond_to?(:sequence) && meta.sequence

        "#{meta.stream}:#{meta.sequence.stream}"
      end

      # Reports whether a candidate key or namespace string is nil or blank.
      #
      # @param value [Object] Candidate string.
      #
      # @return [Boolean]
      def blank?(value) = value.nil? || value.to_s.strip.empty?

      # Applies the configured missing-key policy.
      #
      # @param wrapper [MessageWrapper] Wrapped inbound NATS message.
      #
      # @return [Dry::Monads::Result]
      def handle_missing_key(wrapper) = @on_missing_key == :passthrough ? @app.call(wrapper) : Failure(error: 'missing idempotency key')

      # Returns the configured store or builds a default {Idempotency::Stores::NatsKv} from the message's client.
      #
      # @param wrapper [MessageWrapper] Wrapped inbound NATS message.
      #
      # @return [Object] Store adapter responding to `#claim`, `#complete`, `#release`, `#takeover`.
      # @raise [ConfigurationError] If no store or JetStream client is available.
      def resolve_store(wrapper)
        return @store if @store

        raw = wrapper.raw
        js = @opts[:jetstream] || (raw.nc.jetstream if raw.respond_to?(:nc) && raw.nc.respond_to?(:jetstream))
        raise ConfigurationError, 'IdempotencyMiddleware requires a :store or JetStream-capable NATS connection' unless js

        store_opts = {
          bucket: @opts.fetch(:bucket, Idempotency::Stores::NatsKv::DEFAULT_BUCKET),
          ttl: @opts.fetch(:ttl, Idempotency::Stores::NatsKv::DEFAULT_TTL),
          bucket_options: @opts.fetch(:bucket_options, {}),
        }
        Idempotency::Stores::NatsKv.new(jetstream: js, **store_opts)
      end

      # Handles a delivery whose key already exists in the idempotency store.
      #
      # @param store [Object] Active idempotency store.
      # @param key [String] Namespaced idempotency key.
      # @param existing [Hash] Existing record hash (`{ value:, token: }`).
      # @param wrapper [MessageWrapper] Wrapped inbound NATS message.
      #
      # @return [Dry::Monads::Result]
      def handle_existing(store, key, existing, wrapper)
        record = existing[:value]
        return Success(record['result']) if record['status'] == 'completed'
        return Failure(:in_progress) unless @clock.call >= record['expires_at'].to_f

        status, payload = store.takeover(key, in_progress_record, token: existing[:token])
        status == :claimed ? execute_owned(store, key, payload, wrapper) : Failure(:in_progress)
      end

      # Runs the downstream handler under an owned claim; never releases the claim if `complete` fails.
      #
      # @param store [Object] Active idempotency store.
      # @param key [String] Namespaced idempotency key.
      # @param token [Object] Claim CAS token.
      # @param wrapper [MessageWrapper] Wrapped inbound NATS message.
      #
      # @return [Dry::Monads::Result]
      def execute_owned(store, key, token, wrapper)
        result = invoke_handler(store, key, token, wrapper)
        result.is_a?(Dry::Monads::Success) ? store.complete(key, completed_record(result.value!), token:) : store.release(key, token:)
        result
      end

      # Calls downstream middleware/handler and releases the claim only if downstream raises.
      #
      # @param store [Object] Active idempotency store.
      # @param key [String] Namespaced idempotency key.
      # @param token [Object] Claim CAS token.
      # @param wrapper [MessageWrapper] Wrapped inbound NATS message.
      #
      # @return [Dry::Monads::Result]
      def invoke_handler(store, key, token, wrapper)
        @app.call(wrapper)
      rescue StandardError
        store.release(key, token:)
        raise
      end

      # Reports whether an exception is a transient backend/NATS store failure that should retry via `nak`.
      #
      # @param error [StandardError] Rescued exception.
      #
      # @return [Boolean]
      def retryable_store_error?(error)
        error.is_a?(Idempotency::StoreError) || (defined?(NATS::Error) && error.is_a?(NATS::Error))
      end

      # Builds an `in_progress` claim payload with a lease expiration timestamp.
      #
      # @return [Hash]
      def in_progress_record
        now = @clock.call
        { 'status' => 'in_progress', 'claimed_at' => now, 'expires_at' => now + @lease_ttl }
      end

      # Builds a `completed` record payload carrying the handler result for optional replay.
      #
      # @param value [Object] Handler `Success` payload.
      #
      # @return [Hash]
      def completed_record(value) = { 'status' => 'completed', 'completed_at' => @clock.call, 'result' => value }

      # Validates the configured missing-key policy.
      #
      # @param policy [Symbol, String] Candidate policy value.
      #
      # @return [Symbol]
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
      # @return [Float]
      # @raise [ConfigurationError] If the TTL is not a positive number.
      def validate_lease_ttl!(ttl)
        return ttl.to_f if ttl.is_a?(Numeric) && ttl.positive?

        raise ConfigurationError, "Invalid lease_ttl: #{ttl.inspect}. Expected a positive number."
      end
    end
  end
end
