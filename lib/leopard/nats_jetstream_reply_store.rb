# frozen_string_literal: true

require 'json'
require_relative 'errors'
require_relative 'middleware'

module Rubyists
  module Leopard
    # Persists opt-in durable JetStream handler replies into NATS KeyValue buckets with TTL.
    #
    # Messages without a `Leopard-Reply-Key` header bypass KV completely, preserving
    # zero-overhead fire-and-forget `PubAck` semantics for normal JetStream events.
    class NatsJetstreamReplyStore
      # Wire header specifying the KV key where the server should write a durable reply.
      REPLY_KEY_HEADER = 'Leopard-Reply-Key'

      # Wire header overriding the destination NATS KV bucket for a durable reply.
      REPLY_BUCKET_HEADER = 'Leopard-Reply-Bucket'

      # Wire header suggesting a TTL in seconds when auto-creating a missing reply KV bucket.
      REPLY_TTL_HEADER = 'Leopard-Reply-TTL'

      # Wire header carrying the caller's core-NATS notification subject for live wake-ups.
      NOTIFY_SUBJECT_HEADER = 'Leopard-Notify-Subject'

      # Default NATS KV bucket used for durable JetStream replies.
      DEFAULT_BUCKET = 'leopard_replies'

      # Default reply KV bucket TTL in seconds (5 minutes).
      DEFAULT_TTL = 300

      # Pattern for valid NATS KV bucket names.
      VALID_BUCKET_RE = /\A[a-zA-Z0-9_-]+\z/

      # Pattern for valid NATS KV keys (must not start or end with `.`).
      VALID_KEY_RE = %r{\A[-/_=.a-zA-Z0-9]+\z}

      # Internal NATS and Leopard header prefixes stripped case-insensitively from durable reply envelopes.
      INTERNAL_HEADER_PREFIXES = Middleware::INTERNAL_HEADER_PREFIXES

      @cache_mutex = Mutex.new
      @bucket_cache = ObjectSpace::WeakMap.new

      # Returns a cached `NATS::KeyValue` bucket for `jetstream`, creating it on demand with `ttl`.
      #
      # @param jetstream [Object] Connected `NATS::JetStream` client.
      # @param bucket [String] Validated NATS KV bucket name.
      # @param ttl [Numeric] Bucket TTL in seconds when creating a missing bucket.
      #
      # @return [Object] Bound `NATS::KeyValue` instance.
      def self.fetch_bucket(jetstream, bucket:, ttl:)
        @cache_mutex.synchronize { (@bucket_cache[jetstream] ||= {})[bucket] ||= bind_or_create_bucket(jetstream, bucket:, ttl:) }
      end

      # Binds an existing KV bucket or creates one when missing, rebinding cleanly on concurrent creation.
      #
      # @param jetstream [Object] Connected `NATS::JetStream` client.
      # @param bucket [String] Bucket name.
      # @param ttl [Numeric] Bucket TTL in seconds.
      #
      # @return [Object] Bound `NATS::KeyValue` instance.
      def self.bind_or_create_bucket(jetstream, bucket:, ttl:)
        jetstream.key_value(bucket)
      rescue NATS::KeyValue::BucketNotFoundError
        jetstream.create_key_value(bucket:, ttl:)
      rescue NATS::JetStream::Error::BadRequest
        jetstream.key_value(bucket)
      end

      # Reports whether `bucket` and `key` satisfy NATS KV naming rules.
      #
      # @param bucket [#to_s] Candidate bucket name.
      # @param key [#to_s] Candidate KV key.
      #
      # @return [Boolean]
      def self.valid_target?(bucket, key)
        str = key.to_s
        VALID_BUCKET_RE.match?(bucket.to_s) && !str.empty? && !str.start_with?('.') && !str.end_with?('.') && VALID_KEY_RE.match?(str)
      end

      # Builds a durable reply store when `jetstream` is present, returning `nil` otherwise.
      #
      # @param jetstream [Object, nil] Connected `NATS::JetStream` client.
      # @param logger [#warn, #error] Logger for invalid reply header warnings.
      # @param extra_response_headers [Array<String>, nil] Optional codec-declared extra allowlisted response headers.
      #
      # @return [NatsJetstreamReplyStore, nil]
      def self.for_jetstream(jetstream, logger, extra_response_headers = nil)
        new(jetstream:, logger:, extra_response_headers: Array(extra_response_headers)) if jetstream
      end

      # Builds a durable JetStream reply store.
      #
      # @param jetstream [Object] Connected `NATS::JetStream` client.
      # @param logger [#warn, #error] Logger for invalid reply header warnings.
      # @param default_bucket [String] Fallback KV bucket when `Leopard-Reply-Bucket` is omitted.
      # @param default_ttl [Numeric] Fallback bucket TTL in seconds when creating a missing bucket.
      # @param extra_response_headers [Array<String>] Optional extra allowlisted response headers (from codec `.response_headers`).
      #
      # @return [void]
      def initialize(jetstream:, logger:, default_bucket: DEFAULT_BUCKET, default_ttl: DEFAULT_TTL, extra_response_headers: [])
        @jetstream = jetstream
        @logger = logger
        @default_bucket = default_bucket.to_s
        @default_ttl = parse_positive_ttl(default_ttl) || DEFAULT_TTL
        @extra_response_headers = Array(extra_response_headers)
      end

      # Writes a successful handler reply envelope to NATS KV when `Leopard-Reply-Key` is present.
      #
      # Raises transient KV/NATS errors so callers avoid acknowledging before the reply is persisted.
      #
      # @param wrapper [MessageWrapper] Wrapped JetStream message.
      # @param data [Object] Handler `Success` value.
      # @param bucket [String, nil] Optional endpoint-level default bucket override.
      # @param ttl [Numeric, nil] Optional endpoint-level default TTL override.
      #
      # @return [Integer, nil] Written KV revision, or `nil` when no reply was requested or headers were invalid.
      def write_success(wrapper, data, bucket: nil, ttl: nil)
        write_envelope(wrapper, { 'status' => 'ok', 'headers' => reply_headers_for(wrapper) }.merge(data_fields(data)), bucket:, ttl:)
      end

      # Writes a terminal `Failure` payload to NATS KV when `Leopard-Reply-Key` is present.
      #
      # @param wrapper [MessageWrapper] Wrapped JetStream message.
      # @param failure [Object] Failure value unwrapped from `Dry::Monads::Failure`.
      # @param bucket [String, nil] Optional endpoint-level default bucket override.
      # @param ttl [Numeric, nil] Optional endpoint-level default TTL override.
      #
      # @return [Integer, nil] Written KV revision, or `nil` when skipped or invalid.
      def write_failure(wrapper, failure, bucket: nil, ttl: nil)
        code, description, data = extract_failure_fields(failure)
        write_error(wrapper, code:, description:, data:, bucket:, ttl:)
      end

      # Writes a terminal error reply envelope to NATS KV when `Leopard-Reply-Key` is present.
      #
      # @param wrapper [MessageWrapper] Wrapped JetStream message.
      # @param code [String, Symbol, Integer] Error code surfaced to the waiting client.
      # @param description [String] Human-readable error description.
      # @param data [Object] Optional structured error payload.
      # @param bucket [String, nil] Optional endpoint-level default bucket override.
      # @param ttl [Numeric, nil] Optional endpoint-level default TTL override.
      #
      # @return [Integer, nil] Written KV revision, or `nil` when skipped or invalid.
      def write_error(wrapper, code:, description:, data: nil, bucket: nil, ttl: nil) # rubocop:disable Metrics/ParameterLists
        envelope = {
          'status' => 'error', 'code' => code.to_s, 'description' => description.to_s,
          'headers' => reply_headers_for(wrapper)
        }.merge(data_fields(data))
        write_envelope(wrapper, envelope, bucket:, ttl:)
      end

      private

      # Extracts uniform `(code, description, data)` fields from an arbitrary handler failure payload.
      #
      # @param failure [Object] Handler failure object.
      #
      # @return [Array(String, String, Object)]
      def extract_failure_fields(failure)
        return ['500', failure.message, nil] if failure.is_a?(Exception)
        return ['500', failure.to_s, failure] unless failure.is_a?(Hash)

        extract_hash_failure(failure)
      end

      # Normalizes a Hash failure into `(code, description, data)` while stripping internal `:terminal` control flags.
      #
      # @param failure [Hash] Raw failure hash.
      #
      # @return [Array(String, String, Object)]
      def extract_hash_failure(failure)
        sym = failure.transform_keys { |k| k.respond_to?(:to_sym) ? k.to_sym : k }.except(:terminal)
        desc = sym.values_at(:description, :error, :message).compact.first || sym
        data = sym.fetch(:data) { sym.except(:code, :description, :error, :message).then { |r| r.empty? ? nil : r } }
        [(sym[:code] || '500').to_s, desc.to_s, data]
      end

      # Validates reply target headers and writes a JSON-encoded envelope to NATS KV.
      #
      # @param wrapper [MessageWrapper] Wrapped JetStream message.
      # @param envelope [Hash] Serializable reply envelope.
      # @param bucket [String, nil] Endpoint-level fallback bucket.
      # @param ttl [Numeric, nil] Endpoint-level fallback TTL.
      #
      # @return [Integer, nil]
      def write_envelope(wrapper, envelope, bucket:, ttl:)
        key = wrapper.reply_key
        return nil if blank?(key)

        target_bucket = resolve_bucket(wrapper, bucket)
        return warn_invalid_target(target_bucket, key) unless self.class.valid_target?(target_bucket, key)

        encoded = JSON.generate(envelope)
        revision = self.class.fetch_bucket(@jetstream, bucket: target_bucket, ttl: resolve_ttl(wrapper, ttl)).put(key.to_s, encoded)
        publish_notification(wrapper, encoded)
        revision
      end

      # Fires a best-effort core-NATS wake-up to the caller's notify subject after KV persistence.
      #
      # @param wrapper [MessageWrapper] Wrapped JetStream message.
      # @param encoded [String] JSON-encoded reply envelope.
      #
      # @return [void]
      def publish_notification(wrapper, encoded)
        subject = wrapper.respond_to?(:notify_subject) ? wrapper.notify_subject : nil
        return if blank?(subject) || !@jetstream.respond_to?(:nc) || @jetstream.nc.nil?

        @jetstream.nc.publish(subject.to_s, encoded)
      rescue StandardError => e
        @logger.warn('Failed to publish core-NATS durable reply notification', subject:, error: e.message) if @logger.respond_to?(:warn)
      end

      # Resolves the destination KV bucket from header, endpoint default, or store default.
      #
      # @param wrapper [MessageWrapper] Wrapped message.
      # @param endpoint_bucket [String, nil] Endpoint-level default bucket.
      #
      # @return [String]
      def resolve_bucket(wrapper, endpoint_bucket) = [wrapper.reply_bucket, endpoint_bucket, @default_bucket].find { |c| !blank?(c) }.to_s

      # Resolves the bucket TTL in seconds when creating a missing reply bucket.
      #
      # @param wrapper [MessageWrapper] Wrapped message.
      # @param endpoint_ttl [Numeric, nil] Endpoint-level default TTL.
      #
      # @return [Numeric]
      def resolve_ttl(wrapper, endpoint_ttl) = parse_positive_ttl(wrapper.reply_ttl) || parse_positive_ttl(endpoint_ttl) || @default_ttl

      # Parses a positive integer TTL (in seconds) from a string or numeric value.
      #
      # @param raw [String, Numeric, nil] Candidate TTL value.
      #
      # @return [Integer, nil]
      def parse_positive_ttl(raw)
        return nil if blank?(raw)

        val = Float(raw)
        val.positive? ? val.ceil : nil
      rescue ArgumentError, TypeError
        nil
      end

      # Logs a warning when a message carries an invalid KV reply bucket or key.
      #
      # @param bucket [String] Candidate bucket name.
      # @param key [String] Candidate KV key.
      #
      # @return [nil]
      def warn_invalid_target(bucket, key)
        @logger.warn('Ignoring invalid JetStream KV reply target', bucket:, key:) if @logger.respond_to?(:warn)
        nil
      end

      # Returns allowlisted safe response/codec headers carried on `wrapper` for inclusion in the reply envelope.
      #
      # @param wrapper [MessageWrapper] Wrapped message.
      #
      # @return [Hash{String => String}]
      def reply_headers_for(wrapper)
        headers = wrapper.reply_headers if wrapper.respond_to?(:reply_headers)
        Middleware.filter_safe_response_headers(headers, extra: @extra_response_headers)
      end

      # Returns `'data'` (plus `'data_encoding' => 'base64'` for binary strings) safe for JSON envelopes.
      #
      # @param data [Object] Handler payload.
      #
      # @return [Hash]
      def data_fields(data) = binary_string?(data) ? { 'data' => [data].pack('m0'), 'data_encoding' => 'base64' } : { 'data' => data }

      # Reports whether `value` is a binary (`ASCII-8BIT` or invalid-UTF-8) string.
      #
      # @param value [Object] Candidate payload.
      #
      # @return [Boolean]
      def binary_string?(value) = value.is_a?(String) && (value.encoding == Encoding::ASCII_8BIT || !value.valid_encoding?)

      # Reports whether a string-like value is nil or blank.
      #
      # @param value [Object] Candidate value.
      #
      # @return [Boolean]
      def blank?(value) = value.nil? || value.to_s.strip.empty?
    end
  end
end
