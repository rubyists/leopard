# frozen_string_literal: true

require 'digest'
require 'json'
require_relative '../errors'
require_relative '../nats_jetstream_reply_store'
require_relative 'wire'

module Rubyists
  module Leopard
    class Client
      # Builds, validates, stamps, and decodes deterministic durable JetStream KV reply specs and envelopes.
      module ReplyCodec
        module_function

        # Normalizes and validates a per-call `reply:` option into a reply spec hash.
        #
        # @param subject [String] Fully resolved NATS subject.
        # @param msg_id [String] Call `Nats-Msg-Id`.
        # @param option [Boolean, Hash] Per-call `reply:` option (`true` or `{ bucket:, key:, ttl: }`).
        # @param default_bucket [String] Fallback KV bucket name.
        # @param default_ttl [Integer] Fallback bucket TTL in seconds.
        # @param check_before_publish [Boolean] Whether to check KV before publishing to bypass duplicate publishes.
        #
        # @return [Hash{Symbol => Object}] Normalized `{ bucket:, key:, ttl:, check_before_publish: }` hash.
        # @raise [ConfigurationError] If the option, bucket, or key is invalid.
        def build_spec(subject, msg_id, option, default_bucket:, default_ttl:, check_before_publish: false) # rubocop:disable Metrics/ParameterLists
          opts = option == true ? {} : option
          raise ConfigurationError, "Invalid reply option: #{option.inspect}" unless opts.is_a?(Hash)

          bucket = (opts[:bucket] || default_bucket).to_s
          key = (opts[:key] || reply_key_for(subject, msg_id)).to_s
          validate_target!(bucket, key)
          { bucket:, key:, ttl: resolve_ttl(opts[:ttl], default_ttl), check_before_publish: check_before_publish || !opts[:key].nil? }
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

        # Builds a deterministic, collision-free NATS-KV-safe reply key scoped by `subject` and `msg_id`.
        #
        # Ensures the `msg_id` segment never contains `.`, so splitting at the final `.` uniquely separates
        # `subject` and `msg_id` (preventing `("a.b", "c")` vs `("a", "b.c")` collisions).
        #
        # @param subject [String] Fully resolved NATS subject.
        # @param msg_id [String] `Nats-Msg-Id` for the call.
        #
        # @return [String]
        def reply_key_for(subject, msg_id)
          "#{safe_segment(subject)}.#{safe_msg_id_segment(msg_id)}"
        end

        # Returns `value` directly when valid as a non-reserved NATS KV key segment, or an `h_`-prefixed SHA-256 digest otherwise.
        #
        # @param value [#to_s] Candidate segment.
        #
        # @return [String]
        def safe_segment(value)
          raw = value.to_s
          return raw if !raw.start_with?('h_') && NatsJetstreamReplyStore.valid_target?('b', raw)

          "h_#{Digest::SHA256.hexdigest(raw)}"
        end

        # Returns `msg_id` directly when it is a single dot-free KV token, or an `h_`-prefixed SHA-256 digest otherwise.
        #
        # @param value [#to_s] Candidate `msg_id`.
        #
        # @return [String]
        def safe_msg_id_segment(value)
          raw = value.to_s
          return raw if !raw.include?('.') && !raw.start_with?('h_') && NatsJetstreamReplyStore.valid_target?('b', raw)

          "h_#{Digest::SHA256.hexdigest(raw)}"
        end

        # Decodes a JSON durable reply payload (from core NATS or KV) into `Success(Response)` or `Failure(ErrorResponse)`.
        #
        # @param raw_json [String] JSON-encoded reply envelope.
        # @param subject [String, nil] Target subject associated with the call.
        # @param msg_id [String, nil] Message ID associated with the call.
        # @param raw [Object] Underlying `NATS::Msg` or `NATS::KeyValue::Entry`.
        #
        # @return [Dry::Monads::Result]
        def decode_payload(raw_json, subject:, msg_id:, raw:)
          envelope = JSON.parse(raw_json)
          request = Request.new(subject:, msg_id:, transport: :jetstream)
          headers = envelope['headers'].is_a?(Hash) ? envelope['headers'] : {}
          data = decode_envelope_data(envelope)
          return Wire.success_response(request, data:, headers:, raw:) if envelope['status'] == 'ok'

          Wire.failure_response(
            request, code: envelope['code'] || '500', description: envelope['description'] || 'Handler error',
            data:, headers:, raw:
          )
        end

        # Decodes envelope `'data'`, restoring binary `ASCII-8BIT` bytes when `'data_encoding'` is `'base64'`.
        #
        # @param envelope [Hash] Parsed JSON reply envelope.
        #
        # @return [Object]
        def decode_envelope_data(envelope)
          return envelope['data'].unpack1('m0').b if envelope['data_encoding'] == 'base64' && envelope['data'].is_a?(String)

          envelope['data']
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

        # Reads a single KV key directly without auto-creating missing buckets, returning `nil` when absent.
        #
        # @param jetstream [Object] Connected `NATS::JetStream` client.
        # @param spec [Hash] Normalized `{ bucket:, key: }` reply spec.
        #
        # @return [NATS::KeyValue::Entry, nil]
        def direct_get(jetstream, spec)
          jetstream.key_value(spec[:bucket]).get(spec[:key])
        rescue NATS::KeyValue::BucketNotFoundError, NATS::KeyValue::KeyNotFoundError
          nil
        end

        # Polls `direct_get` until an entry arrives or `timeout` elapses (used for duplicate/reconnect recovery).
        #
        # @param jetstream [Object] Connected `NATS::JetStream` client.
        # @param spec [Hash] Normalized `{ bucket:, key: }` reply spec.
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
