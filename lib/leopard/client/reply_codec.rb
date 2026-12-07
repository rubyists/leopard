# frozen_string_literal: true

require 'digest'
require 'json'
require_relative '../errors'
require_relative '../nats_jetstream_reply_store'
require_relative 'wire'

module Rubyists
  module Leopard
    class Client
      # Builds, validates, stamps, and decodes durable JetStream KV reply specs and envelopes.
      module ReplyCodec
        module_function

        # Normalizes and validates a per-call `reply:` option into `{ bucket:, key:, ttl: }`.
        #
        # @param msg_id [String] Call `Nats-Msg-Id`.
        # @param option [Boolean, Hash] Per-call `reply:` option (`true` or `{ bucket:, key:, ttl: }`).
        # @param client_id [String] Owning client identifier.
        # @param default_bucket [String] Fallback KV bucket name.
        # @param default_ttl [Integer] Fallback bucket TTL in seconds.
        #
        # @return [Hash{Symbol => Object}] Normalized `{ bucket:, key:, ttl: }` hash.
        # @raise [ConfigurationError] If the option, bucket, or key is invalid.
        def build_spec(msg_id, option, client_id:, default_bucket:, default_ttl:)
          opts = option == true ? {} : option
          raise ConfigurationError, "Invalid reply option: #{option.inspect}" unless opts.is_a?(Hash)

          bucket = (opts[:bucket] || default_bucket).to_s
          key = (opts[:key] || reply_key_for(client_id, msg_id)).to_s
          validate_target!(bucket, key)
          { bucket:, key:, ttl: resolve_ttl(opts[:ttl], default_ttl) }
        end

        # Stamps durable KV reply headers onto a request header hash.
        #
        # @param headers [Hash{String => String}] Mutable outbound header hash.
        # @param spec [Hash] Normalized `{ bucket:, key:, ttl: }` reply spec.
        #
        # @return [Hash]
        def apply_headers!(headers, spec)
          headers[NatsJetstreamReplyStore::REPLY_KEY_HEADER] = spec[:key]
          headers[NatsJetstreamReplyStore::REPLY_BUCKET_HEADER] = spec[:bucket]
          headers[NatsJetstreamReplyStore::REPLY_TTL_HEADER] = spec[:ttl].to_s if spec[:ttl]
          headers
        end

        # Builds a NATS-KV-safe default durable reply key scoped to `client_id` and `msg_id`.
        #
        # @param client_id [String] Unique client instance identifier.
        # @param msg_id [String] `Nats-Msg-Id` for the call.
        #
        # @return [String]
        def reply_key_for(client_id, msg_id)
          raw = msg_id.to_s
          leaf = NatsJetstreamReplyStore.valid_target?('b', raw) ? raw : Digest::SHA256.hexdigest(raw)
          "#{client_id}.#{leaf}"
        end

        # Decodes a JSON durable reply KV entry into `Success(Response)` or `Failure(ErrorResponse)`.
        #
        # @param entry [Object] `NATS::KeyValue::Entry` (or object responding to `#value`).
        # @param subject [String, nil] Target subject associated with the call.
        # @param msg_id [String, nil] Message ID associated with the call.
        #
        # @return [Dry::Monads::Result]
        def decode_entry(entry, subject:, msg_id:)
          envelope = JSON.parse(entry.value)
          request = Request.new(subject:, msg_id:, transport: :jetstream)
          headers = envelope['headers'].is_a?(Hash) ? envelope['headers'] : {}
          return Wire.success_response(request, data: envelope['data'], headers:, raw: entry) if envelope['status'] == 'ok'

          Wire.failure_response(
            request, code: envelope['code'] || '500', description: envelope['description'] || 'Handler error',
            data: envelope['data'], headers:, raw: entry
          )
        end

        # Builds a timeout `Failure(ErrorResponse)` for an unanswered durable reply.
        #
        # @param request [Request] Outbound request.
        # @param spec [Hash] Reply spec `{ bucket:, key: }`.
        #
        # @return [Dry::Monads::Failure]
        def timeout_failure(request, spec)
          desc = "Timed out waiting for reply on #{spec[:bucket]}/#{spec[:key]}"
          Wire.failure_response(request, code: :timeout, description: desc, raw: nil)
        end

        # Resolves an optional positive numeric TTL to integer seconds, falling back to `default_ttl`.
        #
        # @param raw [Numeric, nil] Candidate TTL.
        # @param default_ttl [Integer] Fallback TTL.
        #
        # @return [Integer]
        def resolve_ttl(raw, default_ttl)
          raw.is_a?(Numeric) && raw.positive? ? raw.to_f.ceil : default_ttl
        end

        # Validates that `bucket` and `key` are valid NATS KV identifiers.
        #
        # @param bucket [String] Candidate bucket name.
        # @param key [String] Candidate KV key.
        #
        # @return [void]
        # @raise [ConfigurationError] If either is invalid.
        def validate_target!(bucket, key)
          return if NatsJetstreamReplyStore.valid_target?(bucket, key)

          raise ConfigurationError, "Invalid durable reply target: #{bucket}/#{key}"
        end

        # Reads a single KV key directly from `jetstream`, returning `nil` when absent.
        #
        # @param jetstream [Object] Connected `NATS::JetStream` client.
        # @param spec [Hash] Normalized `{ bucket:, key:, ttl: }` reply spec.
        #
        # @return [NATS::KeyValue::Entry, nil]
        def direct_get(jetstream, spec)
          NatsJetstreamReplyStore.fetch_bucket(jetstream, bucket: spec[:bucket], ttl: spec[:ttl]).get(spec[:key])
        rescue NATS::KeyValue::BucketNotFoundError, NATS::KeyValue::KeyNotFoundError
          nil
        end

        # Polls `direct_get` until an entry arrives or `timeout` elapses (for custom non-prefixed keys).
        #
        # @param jetstream [Object] Connected `NATS::JetStream` client.
        # @param spec [Hash] Normalized `{ bucket:, key:, ttl: }` reply spec.
        # @param timeout [Numeric] Max wait seconds.
        #
        # @return [NATS::KeyValue::Entry, nil]
        def poll_for_entry(jetstream, spec, timeout)
          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
          loop do
            entry = direct_get(jetstream, spec)
            return entry if entry || Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

            sleep 0.05
          end
        end

        # Builds a `Failure(ErrorResponse)` for direct KV reply fetch errors.
        #
        # @param subject [String, nil] Optional subject.
        # @param msg_id [String] Message ID.
        # @param error [Exception] Rescued NATS error.
        # @param code [Symbol] Error code override.
        #
        # @return [Dry::Monads::Failure]
        def fetch_error(subject, msg_id, error, code:)
          Wire.failure_response(Request.new(subject:, msg_id:, transport: :jetstream), code:, description: error.message, raw: error)
        end
      end
    end
  end
end
