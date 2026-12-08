# frozen_string_literal: true

require 'digest'
require 'json'
require_relative '../../errors'

module Rubyists
  module Leopard
    # Pluggable idempotency store implementations for {IdempotencyMiddleware}.
    module Idempotency
      # Raised by pluggable idempotency stores on transient/retryable backend failures.
      class StoreError < Error; end

      # Storage adapters backing {IdempotencyMiddleware}.
      module Stores
        # Default idempotency store backed by NATS JetStream KeyValue (`NATS::KeyValue`).
        class NatsKv
          # Default NATS KV bucket name used when none is configured.
          DEFAULT_BUCKET = 'leopard_idempotency'

          # Default key TTL in seconds (24 hours).
          DEFAULT_TTL = 86_400

          # Pattern for valid NATS KV bucket names.
          VALID_BUCKET_RE = /\A[a-zA-Z0-9_-]+\z/

          # Pattern for valid NATS KV keys (must not start or end with `.`).
          VALID_KEY_RE = %r{\A[-/_=.a-zA-Z0-9]+\z}

          @cache_mutex = Mutex.new
          @bucket_cache = ObjectSpace::WeakMap.new

          # Returns a cached `NATS::KeyValue` bucket for a JetStream client, creating it on demand.
          #
          # @param jetstream [Object] Connected `NATS::JetStream` client.
          # @param bucket [String] Validated KV bucket name.
          # @param ttl [Numeric] Bucket TTL in seconds when creating a missing bucket.
          # @param bucket_options [Hash] Additional options forwarded to `create_key_value`.
          #
          # @return [Object] Bound `NATS::KeyValue` instance.
          def self.fetch_bucket(jetstream, bucket:, ttl:, bucket_options: {})
            @cache_mutex.synchronize do
              buckets = (@bucket_cache[jetstream] ||= {})
              buckets[bucket] ||= bind_or_create_bucket(jetstream, bucket:, ttl:, bucket_options:)
            end
          end

          # Binds an existing KV bucket or creates one when not found.
          #
          # @param jetstream [Object] Connected `NATS::JetStream` client.
          # @param bucket [String] Bucket name.
          # @param ttl [Numeric] Bucket TTL in seconds.
          # @param bucket_options [Hash] Extra bucket creation options.
          #
          # @return [Object] Bound `NATS::KeyValue` instance.
          def self.bind_or_create_bucket(jetstream, bucket:, ttl:, bucket_options: {})
            jetstream.key_value(bucket)
          rescue NATS::KeyValue::BucketNotFoundError
            jetstream.create_key_value(bucket:, ttl:, **bucket_options)
          end

          # Normalizes an arbitrary idempotency key into a valid NATS KV key.
          #
          # @param raw_key [#to_s] Caller-supplied idempotency key.
          #
          # @return [String] NATS-safe KV key (or SHA-256 hex digest when unsafe characters are present).
          def self.normalize_key(raw_key)
            str = raw_key.to_s
            return str if valid_kv_key?(str)

            Digest::SHA256.hexdigest(str)
          end

          # Reports whether a string is directly usable as a NATS KV key.
          #
          # @param str [String] Candidate key string.
          #
          # @return [Boolean] `true` when valid without hashing.
          def self.valid_kv_key?(str)
            !str.empty? && !str.start_with?('.') && !str.end_with?('.') && VALID_KEY_RE.match?(str)
          end

          # Builds a NATS KV idempotency store adapter.
          #
          # @param jetstream [Object] Connected `NATS::JetStream` client (or pre-bound KV when `kv:` is given).
          # @param bucket [String] NATS KV bucket name.
          # @param ttl [Numeric] Bucket TTL in seconds when auto-creating the bucket.
          # @param bucket_options [Hash] Extra options passed to `create_key_value`.
          # @param kv_bucket [Object, nil] Optional pre-bound `NATS::KeyValue` instance (useful for testing).
          #
          # @return [void]
          # @raise [ConfigurationError] If the bucket name is invalid.
          def initialize(jetstream: nil, bucket: DEFAULT_BUCKET, ttl: DEFAULT_TTL, bucket_options: {}, kv_bucket: nil)
            validate_bucket!(bucket)
            @jetstream = jetstream
            @bucket = bucket.to_s
            @ttl = ttl
            @bucket_options = bucket_options
            @kv_bucket = kv_bucket
          end

          # Atomically claims an idempotency key if absent; returns existing state otherwise.
          #
          # @param key [#to_s] Idempotency key.
          # @param value [Hash] Claim payload (e.g. `in_progress` record).
          #
          # @return [Array(Symbol, Object)] `[:claimed, revision]` or `[:exists, { value:, token: }]`.
          def claim(key, value)
            normalized = self.class.normalize_key(key)
            [:claimed, kv_bucket.create(normalized, encode(value))]
          rescue NATS::KeyValue::KeyWrongLastSequenceError
            existing = fetch_entry(normalized)
            return claim(key, value) unless existing

            [:exists, existing]
          end

          # Transitions an owned claim to `completed` using its CAS revision token.
          #
          # @param key [#to_s] Idempotency key.
          # @param value [Hash] Completed record payload.
          # @param token [Integer] Revision token returned by {#claim} or {#takeover}.
          #
          # @return [Integer] New KV revision number.
          def complete(key, value, token:)
            kv_bucket.update(self.class.normalize_key(key), encode(value), last: token)
          end

          # Releases an owned `in_progress` claim so a retryable failure can be reprocessed.
          #
          # @param key [#to_s] Idempotency key.
          # @param token [Integer] Revision token returned by {#claim} or {#takeover}.
          #
          # @return [void]
          def release(key, token:)
            kv_bucket.delete(self.class.normalize_key(key), last: token)
          rescue NATS::KeyValue::KeyNotFoundError, NATS::KeyValue::KeyWrongLastSequenceError
            nil
          end

          # Atomically replaces a stale `in_progress` claim via CAS on its last revision.
          #
          # @param key [#to_s] Idempotency key.
          # @param value [Hash] Replacement `in_progress` claim payload.
          # @param token [Integer] Stale record's revision token.
          #
          # @return [Array(Symbol, Object)] `[:claimed, new_revision]` or `[:conflict, existing_or_nil]`.
          def takeover(key, value, token:)
            normalized = self.class.normalize_key(key)
            [:claimed, kv_bucket.update(normalized, encode(value), last: token)]
          rescue NATS::KeyValue::KeyWrongLastSequenceError
            [:conflict, fetch_entry(normalized)]
          end

          private

          # Returns the bound `NATS::KeyValue` bucket for this store.
          #
          # @return [Object] Bound `NATS::KeyValue` instance.
          def kv_bucket
            @kv_bucket ||= self.class.fetch_bucket(@jetstream, bucket: @bucket, ttl: @ttl, bucket_options: @bucket_options)
          end

          # Fetches and decodes the current entry for a normalized key, or `nil` when absent.
          #
          # @param normalized_key [String] Normalized NATS KV key.
          #
          # @return [Hash, nil] `{ value: Hash, token: Integer }` or `nil`.
          def fetch_entry(normalized_key)
            entry = kv_bucket.get(normalized_key)
            { value: decode(entry.value), token: entry.revision }
          rescue NATS::KeyValue::KeyNotFoundError
            nil
          end

          # Serializes a record hash as JSON, Base64-encoding binary `ASCII-8BIT` result strings.
          #
          # @param value [Hash] Record payload.
          #
          # @return [String] JSON-encoded string.
          def encode(value)
            return JSON.generate(value) unless value.is_a?(Hash) && binary_string?(value['result'])

            JSON.generate(value.merge('result' => [value['result']].pack('m0'), 'result_encoding' => 'base64'))
          end

          # Parses a JSON record and restores Base64-encoded binary `ASCII-8BIT` result strings.
          #
          # @param raw [String] Raw JSON string from KV.
          #
          # @return [Hash]
          def decode(raw)
            parsed = JSON.parse(raw)
            return parsed unless parsed.is_a?(Hash) && parsed['result_encoding'] == 'base64' && parsed['result'].is_a?(String)

            parsed.delete('result_encoding')
            parsed.merge('result' => parsed['result'].unpack1('m0').b)
          end

          # Reports whether `value` is a binary (`ASCII-8BIT` or invalid-UTF-8) string.
          #
          # @param value [Object] Candidate value.
          #
          # @return [Boolean]
          def binary_string?(value) = value.is_a?(String) && (value.encoding == Encoding::ASCII_8BIT || !value.valid_encoding?)

          # Validates that the configured bucket name matches NATS KV bucket rules.
          #
          # @param bucket [#to_s] Candidate bucket name.
          #
          # @return [void]
          # @raise [ConfigurationError] If the bucket name is invalid.
          def validate_bucket!(bucket)
            return if VALID_BUCKET_RE.match?(bucket.to_s)

            raise ConfigurationError, "Invalid NATS KV bucket name: #{bucket.inspect}"
          end
        end
      end
    end
  end
end
