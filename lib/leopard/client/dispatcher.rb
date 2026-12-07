# frozen_string_literal: true

require 'dry/monads'
require 'json'
require_relative 'response'

module Rubyists
  module Leopard
    class Client
      # Executes a prepared {Request} over `:service_api` or `:jetstream` with retry and JSON handling.
      class Dispatcher
        include Dry::Monads[:result]

        # Service API error description header.
        ERROR_HEADER = 'Nats-Service-Error'

        # Service API error code header.
        ERROR_CODE_HEADER = 'Nats-Service-Error-Code'

        # Builds a transport dispatcher for a {Client}.
        #
        # @param client [Object] Connected `NATS::Client`.
        # @param retries [Integer] Number of retries on transient timeout/IO errors.
        # @param retry_delay [Numeric] Delay in seconds between retries.
        #
        # @return [void]
        def initialize(client:, retries: 0, retry_delay: 0.1)
          @client = client
          @retries = retries
          @retry_delay = retry_delay
        end

        # Sends a {Request} using its resolved transport and returns a `Dry::Monads::Result`.
        #
        # @param request [Request] Prepared outbound request.
        #
        # @return [Dry::Monads::Result] `Success(Response)` or `Failure(ErrorResponse)`.
        def call(request)
          dispatch_attempt(request, 0)
        end

        private

        # Executes an attempt, retrying transient timeouts and IO errors with the same `Nats-Msg-Id`.
        #
        # @param request [Request] Outbound request.
        # @param attempt [Integer] Zero-based attempt number.
        #
        # @return [Dry::Monads::Result]
        def dispatch_attempt(request, attempt)
          dispatch_once(request)
        rescue NATS::Timeout => e
          retry_or_fail(request, :timeout, e, attempt + 1)
        rescue NATS::IO::NoRespondersError => e
          failure_response(request, code: :no_responders, description: e.message, raw: e)
        rescue NATS::JetStream::Error::NoStreamResponse => e
          failure_response(request, code: :no_stream_response, description: e.message, raw: e)
        rescue NATS::IO::Error => e
          retry_or_fail(request, :transport_error, e, attempt + 1)
        end

        # Dispatches a single attempt over the request's selected transport.
        #
        # @param request [Request] Outbound request.
        #
        # @return [Dry::Monads::Result] `Success(Response)` or `Failure(ErrorResponse)`.
        def dispatch_once(request)
          return dispatch_jetstream(request) if request.transport == :jetstream

          dispatch_service_api(request)
        end

        # Publishes to JetStream and wraps the confirmed `PubAck` in `Success(Response)`.
        #
        # @param request [Request] Outbound JetStream request.
        #
        # @return [Dry::Monads::Success] `Success(Response)`.
        def dispatch_jetstream(request)
          params = { header: request.headers, timeout: request.timeout }.merge(request.options || {})
          ack = @client.jetstream.publish(request.subject, serialize(request.payload), **params)
          data = { stream: ack.stream, seq: ack.seq, duplicate: ack.duplicate == true, msg_id: request.msg_id }
          Success(build_response(request, data:, headers: {}, raw: ack))
        end

        # Sends a Service API request/reply call and decodes normal or error replies.
        #
        # @param request [Request] Outbound Service API request.
        #
        # @return [Dry::Monads::Result] `Success(Response)` or `Failure(ErrorResponse)`.
        def dispatch_service_api(request)
          msg = @client.request(request.subject, serialize(request.payload), header: request.headers, timeout: request.timeout)
          headers = msg.header.to_h
          return service_error_failure(request, msg, headers) if headers[ERROR_HEADER] || headers[ERROR_CODE_HEADER]

          Success(build_response(request, data: parse_data(msg.data), headers:, raw: msg))
        end

        # Retries transient errors up to `@retries` times using the same `Nats-Msg-Id`, or returns `Failure`.
        #
        # @param request [Request] Outbound request.
        # @param code [Symbol] Error code if retries are exhausted.
        # @param error [Exception] Rescued transport exception.
        # @param failed_attempts [Integer] Total failed attempts so far.
        #
        # @return [Dry::Monads::Result] Retried call result or `Failure(ErrorResponse)`.
        def retry_or_fail(request, code, error, failed_attempts)
          if failed_attempts <= @retries
            sleep(@retry_delay) if @retry_delay.positive?
            return dispatch_attempt(request, failed_attempts)
          end

          failure_response(request, code:, description: error.message, raw: error)
        end

        # Wraps a Service API error reply in `Failure(ErrorResponse)`.
        #
        # @param request [Request] Outbound request.
        # @param msg [NATS::Msg] Error reply message.
        # @param headers [Hash] Reply headers.
        #
        # @return [Dry::Monads::Failure] `Failure(ErrorResponse)`.
        def service_error_failure(request, msg, headers)
          failure_response(
            request,
            code: headers[ERROR_CODE_HEADER] || '500',
            description: headers[ERROR_HEADER] || 'Service error',
            data: parse_data(msg.data),
            headers:,
            raw: msg,
          )
        end

        # Constructs a {Response} struct for a successful delivery.
        #
        # @param request [Request] Outbound request.
        # @param data [Object] Decoded payload or PubAck metadata.
        # @param headers [Hash] Response headers.
        # @param raw [Object] Raw `NATS::Msg` or `PubAck`.
        #
        # @return [Response]
        def build_response(request, data:, headers:, raw:)
          Response.new(data:, headers:, raw:, transport: request.transport, subject: request.subject, msg_id: request.msg_id)
        end

        # Wraps an error outcome in `Failure(ErrorResponse)`.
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
          Failure(ErrorResponse.new(
            code:, description:, data:, headers:, raw:,
            transport: request.transport, subject: request.subject, msg_id: request.msg_id
          ))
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

        # Parses JSON response payloads, returning raw String bytes on non-JSON or binary replies.
        #
        # @param raw [String, nil] Raw response body.
        #
        # @return [Object] Parsed JSON value or raw String.
        def parse_data(raw)
          return '' if raw.nil? || raw.empty?

          JSON.parse(raw)
        rescue JSON::ParserError
          raw
        end
      end
    end
  end
end
