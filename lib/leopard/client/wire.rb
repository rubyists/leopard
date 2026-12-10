# frozen_string_literal: true

require 'dry/monads'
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

        # Validates an outbound wire payload is `nil` or a `String`, raising `TypeError` for unencoded objects.
        #
        # @param payload [String, nil] Outbound payload prepared by codec middleware.
        #
        # @return [String] Wire payload bytes.
        # @raise [TypeError] If `payload` is neither `nil` nor a `String`.
        def serialize(payload)
          return '' if payload.nil?
          return payload if payload.is_a?(String)

          raise TypeError, "Unencoded non-String payload (#{payload.class}): register a CodecMiddleware"
        end

        # Reports whether response headers indicate a NATS Service API error reply.
        #
        # @param headers [Hash] Response headers.
        #
        # @return [Boolean]
        def service_error?(headers) = headers.key?(ERROR_HEADER) || headers.key?(ERROR_CODE_HEADER)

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
          failure_response(request, code:, description:, data: msg.data.nil? ? '' : msg.data, headers:, raw: msg)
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

        # Composes a Rack-style middleware tuple array around `terminal` in reverse registration order.
        #
        # @param entries [Array<Array>] Middleware registration tuples `[klass, args, kwargs, blk]`.
        # @param terminal [#call] Core callable wrapped by the middleware stack.
        #
        # @return [#call]
        def compose_stack(entries, terminal)
          entries.reverse_each.reduce(terminal) { |app, entry| instantiate_middleware(app, entry) }
        end

        # Decodes a fetched durable reply through registered codec middlewares from innermost to outermost
        # via `#decode_response` without invoking outbound request encoding (`#call`).
        #
        # @param entries [Array<Array>] Codec middleware registration tuples `[klass, args, kwargs, blk]`.
        # @param result [Dry::Monads::Result] Fetched durable reply result.
        #
        # @return [Dry::Monads::Result]
        def decode_reply(entries, result)
          noop = ->(env) { env }
          entries.reverse_each.reduce(result) do |current, entry|
            codec = instantiate_middleware(noop, entry)
            codec.respond_to?(:decode_response) ? codec.decode_response(current) : current
          end
        end

        # Instantiates a single client middleware registration tuple around `app`.
        #
        # @param app [#call] Downstream middleware or terminal callable.
        # @param entry [Array] Registration tuple `[klass, args, kwargs, blk]`.
        #
        # @return [Object] Instantiated middleware.
        def instantiate_middleware(app, entry)
          klass, args, kwargs, blk = entry
          kwargs.empty? ? klass.new(app, *args, &blk) : klass.new(app, *args, **kwargs, &blk)
        end
      end
    end
  end
end
