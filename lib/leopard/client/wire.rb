# frozen_string_literal: true

require 'dry/monads'
require 'json'
require_relative 'response'

module Rubyists
  module Leopard
    class Client
      # Wire serialization, JetStream expectation header mapping, and response builders.
      module Wire
        # Service API error description header.
        ERROR_HEADER = 'Nats-Service-Error'

        # Service API error code header.
        ERROR_CODE_HEADER = 'Nats-Service-Error-Code'

        # Maps Leopard JetStream publish expectation options to NATS wire headers.
        EXPECTED_HEADER_MAP = {
          stream: 'Nats-Expected-Stream',
          expected_stream: 'Nats-Expected-Stream',
          expected_last_msg_id: 'Nats-Expected-Last-Msg-Id',
          expected_last_sequence: 'Nats-Expected-Last-Sequence',
          expected_last_subject_sequence: 'Nats-Expected-Last-Subject-Sequence',
        }.freeze

        # Valid top-level JSON keys returned in a JetStream `PubAck` payload.
        PUB_ACK_KEYS = %w[stream seq duplicate domain val batch count].freeze

        module_function

        # Translates JetStream expectation options into wire headers and returns remaining publish options.
        #
        # @param request [Request] Outbound client request.
        #
        # @return [Array(Hash, Hash)] `[merged_headers, extra_publish_options]`.
        def jetstream_publish_args(request)
          extra = (request.options || {}).dup
          extra.delete(:_reply)
          headers = request.headers.dup
          EXPECTED_HEADER_MAP.each do |opt_key, header_name|
            val = extra.delete(opt_key)
            headers[header_name] = val.to_s unless val.nil?
          end
          [headers, extra]
        end

        # Serializes non-String payloads to JSON; preserves String/binary payloads (such as Protobuf) as-is.
        #
        # @param payload [Object] Outbound payload.
        #
        # @return [String] Wire payload bytes.
        def serialize(payload)
          return '' if payload.nil?

          payload.is_a?(String) ? payload : JSON.generate(payload)
        end

        # Parses JSON response payloads, returning raw String bytes on non-JSON content types or parse failures.
        #
        # @param raw [String, nil] Raw response body.
        # @param headers [Hash] Optional response headers used to skip JSON parsing for binary content types.
        #
        # @return [Object] Parsed JSON value or raw String.
        def parse_data(raw, headers: {})
          return '' if raw.nil? || raw.empty?
          return raw unless json_content_type?(headers)

          JSON.parse(raw)
        rescue JSON::ParserError
          raw
        end

        # Reports whether `headers` indicates JSON or omits `Content-Type`.
        #
        # @param headers [Hash] Response headers.
        #
        # @return [Boolean]
        def json_content_type?(headers)
          ct = headers.find { |k, _| k.to_s.casecmp?('content-type') }&.last.to_s.strip
          ct.empty? || ct.downcase.include?('json')
        end

        # Reports whether response headers indicate a NATS Service API error reply.
        #
        # @param headers [Hash] Response headers.
        #
        # @return [Boolean]
        def service_error?(headers) = headers.key?(ERROR_HEADER) || headers.key?(ERROR_CODE_HEADER)

        # Reports whether a decoded reply matches a JetStream `PubAck` JSON object.
        #
        # @param body [Object] Decoded reply body.
        # @param headers [Hash] Reply headers.
        #
        # @return [Boolean]
        def pub_ack_payload?(body, headers)
          headers.empty? && body.is_a?(Hash) && body['stream'].is_a?(String) &&
            body['seq'].is_a?(Integer) && (body.keys - PUB_ACK_KEYS).empty?
        end

        # Reports whether a decoded reply is a JetStream API error payload.
        #
        # @param body [Object] Decoded reply body.
        # @param headers [Hash] Reply headers.
        #
        # @return [Boolean]
        def jetstream_error_payload?(body, headers)
          headers.empty? && body.is_a?(Hash) && body['error'].is_a?(Hash) && body['error']['code'].is_a?(Integer)
        end

        # Builds a `NATS::JetStream::PubAck` from a decoded JSON hash.
        #
        # @param body [Hash] Decoded PubAck JSON hash.
        #
        # @return [NATS::JetStream::PubAck]
        def build_pub_ack(body) = NATS::JetStream::PubAck.new(body.transform_keys(&:to_sym))

        # Builds a `NATS::JetStream::Error::APIError` from a decoded JetStream error hash.
        #
        # @param body [Hash] Decoded JetStream reply hash containing an `'error'` object.
        #
        # @return [NATS::JetStream::Error::APIError]
        def build_api_error(body) = NATS::JetStream::Error::APIError.new(body['error'].transform_keys(&:to_sym))

        # Wraps a successful response payload in `Dry::Monads::Success(Response)`.
        #
        # @param request [Request] Outbound request.
        # @param data [Object] Decoded payload or PubAck metadata.
        # @param headers [Hash] Response headers.
        # @param raw [Object] Raw `NATS::Msg` or `PubAck`.
        #
        # @return [Dry::Monads::Success]
        def success_response(request, data:, headers:, raw:)
          res = Response.new(data:, headers:, raw:, transport: request.transport, subject: request.subject, msg_id: request.msg_id)
          Dry::Monads::Result::Success.new(res)
        end

        # Wraps a confirmed `PubAck` in `Dry::Monads::Success(Response)`.
        #
        # @param request [Request] Outbound request.
        # @param ack [NATS::JetStream::PubAck] Confirmed publish ack.
        #
        # @return [Dry::Monads::Success]
        def pub_ack_success(request, ack)
          data = { stream: ack.stream, seq: ack.seq, duplicate: ack.duplicate == true, msg_id: request.msg_id }
          success_response(request, data:, headers: {}, raw: ack)
        end

        # Finalizes a JetStream `PubAck`, failing fast when a stream-scoped duplicate belongs to a different subject.
        #
        # @param client [Object] Connected `NATS::Client`.
        # @param request [Request] Outbound request.
        # @param ack [NATS::JetStream::PubAck] Confirmed publish ack.
        #
        # @return [Dry::Monads::Result] `Success(Response)` or `Failure(ErrorResponse)` on cross-subject dedup collision.
        def finalize_pub_ack(client, request, ack)
          orig = duplicate_original_subject(client, ack)
          return pub_ack_success(request, ack) unless orig && orig != request.subject

          desc = "Nats-Msg-Id #{request.msg_id.inspect} was deduplicated against #{orig.inspect} in stream #{ack.stream} (seq #{ack.seq})"
          failure_response(request, code: :duplicate_subject_mismatch, description: desc, raw: ack)
        end

        # Looks up the stored message subject for a duplicate `PubAck` when JetStream exposes `get_msg`.
        #
        # @param client [Object] Connected `NATS::Client`.
        # @param ack [NATS::JetStream::PubAck] Confirmed publish ack.
        #
        # @return [String, nil] Original stored subject, or `nil` when not a duplicate or unavailable.
        def duplicate_original_subject(client, ack)
          return nil unless ack.duplicate == true && ack.stream && ack.seq

          fetch_stored_subject(client, ack.stream, ack.seq)
        end

        # Fetches the original message's subject from JetStream for a stream sequence, returning `nil` if unavailable.
        #
        # @param client [Object] Connected `NATS::Client`.
        # @param stream [String] JetStream stream name.
        # @param seq [Integer] Stream sequence number.
        #
        # @return [String, nil]
        def fetch_stored_subject(client, stream, seq)
          js = client.jetstream if client.respond_to?(:jetstream)
          js.get_msg(stream, seq:)&.subject if js.respond_to?(:get_msg)
        rescue NATS::Error
          nil
        end

        # Wraps a Service API error reply in `Dry::Monads::Failure(ErrorResponse)`.
        #
        # @param request [Request] Outbound request.
        # @param msg [NATS::Msg] Error reply message.
        # @param headers [Hash] Reply headers.
        #
        # @return [Dry::Monads::Failure]
        def service_error_failure(request, msg, headers)
          code = headers[ERROR_CODE_HEADER] || '500'
          description = headers[ERROR_HEADER] || 'Service error'
          failure_response(request, code:, description:, data: parse_data(msg.data, headers:), headers:, raw: msg)
        end

        # Wraps an error outcome in `Dry::Monads::Failure(ErrorResponse)`.
        #
        # @param request [Request] Outbound request.
        # @param code [Symbol, String] Error code.
        # @param description [String] Error description.
        # @param raw [Object] Underlying exception or reply message.
        # @param data [Object] Optional parsed error payload.
        # @param headers [Hash] Optional response headers.
        #
        # @return [Dry::Monads::Failure]
        def failure_response(request, code:, description:, raw:, data: nil, headers: {}) # rubocop:disable Metrics/ParameterLists
          err = ErrorResponse.new(code:, description:, data:, headers:, raw:, transport: request.transport,
            subject: request.subject, msg_id: request.msg_id)
          Dry::Monads::Result::Failure.new(err)
        end

        # Wraps a NATS timeout or transport exception in `Dry::Monads::Failure(ErrorResponse)`.
        #
        # @param request [Request] Outbound request.
        # @param error [Exception] Rescued NATS error.
        #
        # @return [Dry::Monads::Failure]
        def transport_failure(request, error)
          failure_response(request, code: error.is_a?(NATS::Timeout) ? :timeout : :transport_error, description: error.message, raw: error)
        end

        # Maps non-retryable NATS dispatch exceptions to a terminal `Failure(ErrorResponse)`, or returns `nil` if retryable.
        #
        # `NoRespondersError` is only terminal on `:service_api` calls; during `:auto` JetStream probing or `:jetstream`
        # KV/API operations it indicates JetStream unavailability and stays retryable as `:transport_error`.
        #
        # @param request [Request] Outbound request.
        # @param error [NATS::Error] Rescued NATS exception.
        #
        # @return [Dry::Monads::Failure, nil]
        def terminal_dispatch_failure(request, error)
          case error
          when NATS::IO::NoRespondersError
            failure_response(request, code: :no_responders, description: error.message, raw: error) if request.transport == :service_api
          when NATS::JetStream::Error::NoStreamResponse
            failure_response(request, code: :no_stream_response, description: error.message, raw: error)
          when NATS::JetStream::Error::APIError
            jetstream_api_failure(request, error) if error.code.to_i < 500
          end
        end

        # Wraps a non-retryable JetStream `APIError` in `Dry::Monads::Failure(ErrorResponse)`.
        #
        # @param request [Request] Outbound request.
        # @param error [NATS::JetStream::Error::APIError] JetStream API error.
        #
        # @return [Dry::Monads::Failure]
        def jetstream_api_failure(request, error)
          failure_response(request, code: (error.err_code || error.code || :jetstream_api_error).to_s,
            description: error.description || error.message, raw: error)
        end
      end
    end
  end
end
