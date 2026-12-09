# frozen_string_literal: true

require 'dry/monads'
require_relative 'pub_ack_verifier'
require_relative 'response'
require_relative 'wire'

module Rubyists
  module Leopard
    class Client
      # Executes a prepared {Request} over `:service_api` or `:jetstream` with bounded retries,
      # transport resolution, migration fallback, and zero-gap cutover reply normalization.
      class Dispatcher
        # Error codes that trigger self-healing transport cache invalidation in `:auto` mode.
        MIGRATION_ERROR_CODES = %i[no_responders no_stream_response].freeze

        # Builds a transport dispatcher for a {Client}.
        #
        # @param client [Object] Connected `NATS::Client`.
        # @param resolver [TransportResolver, nil] Transport resolver used when `mode` is `:auto`.
        # @param reply_watcher [ReplyWatcher, nil] Optional durable KV reply watcher for `reply: true` calls.
        # @param mode [Symbol] Requested transport mode (`:auto`, `:service_api`, or `:jetstream`).
        # @param retries [Integer] Number of retries on transient timeout/IO errors.
        # @param retry_delay [Numeric] Delay in seconds between retries.
        #
        # @return [void]
        def initialize(client:, resolver: nil, reply_watcher: nil, mode: :auto, retries: 0, retry_delay: 0.1) # rubocop:disable Metrics/ParameterLists
          @client = client
          @resolver = resolver
          @reply_watcher = reply_watcher
          @mode = mode
          @retries = retries
          @retry_delay = retry_delay
        end

        # Sends a {Request} using its resolved transport and returns a `Dry::Monads::Result`.
        #
        # Performs auto-resolution and one-shot migration fallback inside this terminal boundary so
        # outer client middleware runs strictly once per logical call.
        #
        # @param request [Request] Prepared outbound request.
        #
        # @return [Dry::Monads::Result] `Success(Response)` or `Failure(ErrorResponse)`.
        def call(request)
          result = dispatch_attempt(request, 0)
          return result unless @mode == :auto && @resolver && request.transport != :auto && migration_code?(result)

          fallback_after_migration(request, result)
        end

        private

        # Reports whether `result` is a `Failure` whose error code triggers transport migration re-probing.
        #
        # @param result [Dry::Monads::Result] Attempt result.
        #
        # @return [Boolean]
        def migration_code?(result) = result.failure? && MIGRATION_ERROR_CODES.include?(result.failure.code)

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

        # Publishes to JetStream, translating expectation options to headers and handling zero-gap cutovers in `:auto` mode.
        #
        # @param request [Request] Outbound JetStream request.
        #
        # @return [Dry::Monads::Result] `Success(Response)` or `Failure(ErrorResponse)`.
        def dispatch_jetstream(request)
          return publish_jetstream_request(request) unless (spec = request.options&.[](:_reply)) && @reply_watcher

          @reply_watcher.with_reply(request, spec) { publish_jetstream_request(request) }
        end

        # Publishes to JetStream via raw request (`:auto`) or `js.publish`.
        #
        # @param request [Request] Outbound JetStream request.
        #
        # @return [Dry::Monads::Result]
        def publish_jetstream_request(request)
          headers, extra = Wire.jetstream_publish_args(request)
          return dispatch_jetstream_auto(request, headers) if @mode == :auto && extra.empty? && @client.respond_to?(:request)

          opts = { header: headers, timeout: request.timeout, **extra }
          PubAckVerifier.finalize(@client, request, @client.jetstream.publish(request.subject, Wire.serialize(request.payload), **opts))
        end

        # Sends a raw NATS request for `:auto` JetStream calls so non-PubAck Service API cutover replies are normalized cleanly.
        #
        # @param request [Request] Outbound request.
        # @param headers [Hash] Outbound headers including translated `Nats-Expected-*` preconditions.
        #
        # @return [Dry::Monads::Result]
        def dispatch_jetstream_auto(request, headers)
          msg = @client.request(request.subject, Wire.serialize(request.payload), header: headers, timeout: request.timeout)
          decode_jetstream_reply(request, msg)
        rescue NATS::IO::NoRespondersError
          raise NATS::JetStream::Error::NoStreamResponse, 'nats: no response from stream'
        end

        # Classifies a raw reply received on an `:auto` JetStream dispatch.
        #
        # @param request [Request] Outbound request.
        # @param msg [NATS::Msg] Raw reply message.
        #
        # @return [Dry::Monads::Result]
        def decode_jetstream_reply(request, msg)
          reply_headers = msg.header.to_h
          return normalize_service_api_cutover(request, msg, reply_headers) if Wire.service_error?(reply_headers)

          body = Wire.parse_data(msg.data, headers: reply_headers)
          raise Wire.build_api_error(body) if Wire.jetstream_error_payload?(body, reply_headers)
          return PubAckVerifier.finalize(@client, request, Wire.build_pub_ack(body)) if Wire.pub_ack_payload?(body, reply_headers)

          normalize_service_api_cutover(request, msg, reply_headers, body)
        end

        # Normalizes an application reply received after a zero-gap JetStream-to-Service-API cutover without resending.
        #
        # @param request [Request] Outbound request.
        # @param msg [NATS::Msg] Raw Service API reply.
        # @param headers [Hash] Reply headers.
        # @param body [Object, nil] Already-parsed body, when available.
        #
        # @return [Dry::Monads::Result]
        def normalize_service_api_cutover(request, msg, headers, body = nil)
          @resolver&.update(request.subject, :service_api, reason: 'received Service API reply on JetStream subject')
          request.transport = :service_api
          return Wire.service_error_failure(request, msg, headers) if Wire.service_error?(headers)

          Wire.success_response(request, data: body.nil? ? Wire.parse_data(msg.data, headers:) : body, headers:, raw: msg)
        end

        # Sends a Service API request/reply call and decodes normal, error, or zero-gap JetStream cutover replies.
        #
        # @param request [Request] Outbound Service API request.
        #
        # @return [Dry::Monads::Result] `Success(Response)` or `Failure(ErrorResponse)`.
        def dispatch_service_api(request)
          outbound_headers = @mode == :auto ? Wire.jetstream_publish_args(request).first : request.headers
          msg = @client.request(request.subject, Wire.serialize(request.payload), header: outbound_headers, timeout: request.timeout)
          headers = msg.header.to_h
          Wire.service_error?(headers) ? Wire.service_error_failure(request, msg, headers) : decode_service_api_reply(request, msg, headers)
        end

        # Decodes a non-error Service API reply, normalizing confirmed JetStream PubAcks or API errors on zero-gap cutover.
        #
        # @param request [Request] Outbound request.
        # @param msg [NATS::Msg] Reply message.
        # @param headers [Hash] Reply headers.
        #
        # @return [Dry::Monads::Result]
        def decode_service_api_reply(request, msg, headers)
          body = Wire.parse_data(msg.data, headers:)
          raise_cutover_api_error!(request, body, headers)
          return Wire.success_response(request, data: body, headers:, raw: msg) unless confirmed_cutover?(request, body, headers)

          request.transport = :jetstream
          ack = PubAckVerifier.finalize(@client, request, Wire.build_pub_ack(body))
          return ack if ack.failure?

          (spec = request.options&.[](:_reply)) && @reply_watcher ? @reply_watcher.poll(request, spec) : ack
        end

        # Raises a JetStream `APIError` and updates the cache when a cached `:service_api` call hits a JetStream error after cutover.
        #
        # @param request [Request] Outbound request.
        # @param body [Object] Decoded reply body.
        # @param headers [Hash] Reply headers.
        #
        # @return [void]
        def raise_cutover_api_error!(request, body, headers)
          return unless @mode == :auto && Wire.jetstream_error_payload?(body, headers) && @resolver&.confirm_jetstream(request.subject)

          request.transport = :jetstream
          raise Wire.build_api_error(body)
        end

        # Reports whether a Service API reply is a confirmed JetStream PubAck during an `:auto` cutover.
        #
        # @param request [Request] Outbound request.
        # @param body [Object] Decoded reply body.
        # @param headers [Hash] Reply headers.
        #
        # @return [Boolean]
        def confirmed_cutover?(request, body, headers)
          @mode == :auto && Wire.pub_ack_payload?(body, headers) &&
            @resolver&.confirm_jetstream(request.subject, expected_stream: body['stream']) == true
        end

        # Re-resolves a migrated subject with bounded retries and retries dispatch once on the new transport.
        #
        # @param request [Request] Already-transformed outbound request.
        # @param original_result [Dry::Monads::Failure] Initial migration error result.
        #
        # @return [Dry::Monads::Result]
        def fallback_after_migration(request, original_result)
          re_resolved = re_resolve_attempt(request, original_result.failure.code.to_s, 0)
          return re_resolved if re_resolved.is_a?(Dry::Monads::Failure)
          return original_result unless re_resolved

          request.transport = re_resolved
          dispatch_attempt(request, 0)
        end

        # Re-probes transport mapping under the same bounded timeout/IO retry policy as dispatch.
        #
        # @param request [Request] Outbound request.
        # @param reason [String] Migration error code.
        # @param attempt [Integer] Zero-based retry count.
        #
        # @return [Symbol, Dry::Monads::Failure, nil]
        def re_resolve_attempt(request, reason, attempt)
          @resolver.re_resolve(request.subject, previous: request.transport, reason:)
        rescue NATS::Timeout, NATS::IO::Error => e
          return Wire.transport_failure(request, e) if attempt >= @retries

          sleep(@retry_delay) if @retry_delay.positive?
          re_resolve_attempt(request, reason, attempt + 1)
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
