# frozen_string_literal: true

require 'dry/monads'
require_relative 'pub_ack_verifier'
require_relative 'response'
require_relative 'wire'

module Rubyists
  module Leopard
    class Client
      # Executes a prepared {Request} over `:service_api` or `:jetstream` with bounded retries
      # and one-time subject-to-transport auto-resolution.
      class Dispatcher
        # Builds a transport dispatcher for a {Client}.
        #
        # @param client [Object] Connected `NATS::Client`.
        # @param resolver [TransportResolver, nil] Transport resolver used when `request.transport` is `:auto`.
        # @param reply_watcher [ReplyWatcher, nil] Optional durable KV reply watcher for `reply: true` calls.
        # @param retries [Integer] Number of retries on transient timeout/IO errors.
        # @param retry_delay [Numeric] Delay in seconds between retries.
        #
        # @return [void]
        def initialize(client:, resolver: nil, reply_watcher: nil, retries: 0, retry_delay: 0.1)
          @client = client
          @resolver = resolver
          @reply_watcher = reply_watcher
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
          request.transport = @resolver.resolve(request.subject) if request.transport == :auto
          request.transport == :jetstream ? dispatch_jetstream(request) : dispatch_service_api(request)
        rescue NATS::Error => e
          handle_dispatch_error(request, e, attempt)
        end

        # Routes NATS transport and JetStream exceptions to retries or terminal `Failure` responses.
        #
        # @param request [Request] Outbound request.
        # @param error [NATS::Error] Rescued NATS exception.
        # @param try [Integer] Zero-based attempt number.
        #
        # @return [Dry::Monads::Result]
        def handle_dispatch_error(request, error, try)
          Wire.terminal_dispatch_failure(request, error) ||
            retry_or_fail(request, error.is_a?(NATS::Timeout) ? :timeout : :transport_error, error, try + 1)
        end

        # Publishes to JetStream, optionally coordinating a durable KV reply via {ReplyWatcher}.
        #
        # @param request [Request] Outbound JetStream request.
        #
        # @return [Dry::Monads::Result] `Success(Response)` or `Failure(ErrorResponse)`.
        def dispatch_jetstream(request)
          return publish_jetstream_request(request) unless (spec = request.options&.[](:_reply)) && @reply_watcher

          @reply_watcher.with_reply(request, spec) { publish_jetstream_request(request) }
        end

        # Publishes to JetStream via `js.publish`, translating expectation options to NATS headers.
        #
        # @param request [Request] Outbound JetStream request.
        #
        # @return [Dry::Monads::Result]
        def publish_jetstream_request(request)
          headers, extra = Wire.jetstream_publish_args(request)
          opts = { header: headers, timeout: request.timeout, **extra }
          ack = @client.jetstream.publish(request.subject, Wire.serialize(request.payload), **opts)
          PubAckVerifier.finalize(@client, request, ack)
        end

        # Sends a Service API request/reply call and decodes normal or error replies.
        #
        # @param request [Request] Outbound Service API request.
        #
        # @return [Dry::Monads::Result] `Success(Response)` or `Failure(ErrorResponse)`.
        def dispatch_service_api(request)
          msg = @client.request(request.subject, Wire.serialize(request.payload), header: request.headers, timeout: request.timeout)
          headers = msg.header.to_h
          return Wire.service_error_failure(request, msg, headers) if Wire.service_error?(headers)

          Wire.success_response(request, data: Wire.parse_data(msg.data, headers:), headers:, raw: msg)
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
          return Wire.failure_response(request, code:, description: error.message, raw: error) if failed_attempts > @retries

          sleep(@retry_delay) if @retry_delay.positive?
          dispatch_attempt(request, failed_attempts)
        end
      end
    end
  end
end
