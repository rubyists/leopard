# frozen_string_literal: true

require 'json'
require_relative 'codec_middleware'

module Rubyists
  module Leopard
    # Built-in JSON codec middleware for both Leopard server (`MessageWrapper`) and client (`Client::Request`) stacks.
    #
    # Handles requests and responses whose `Content-Type` is omitted or contains `json` (e.g. `application/json`,
    # `application/vnd.api+json`), passing non-JSON frames (such as `application/x-protobuf` or
    # `application/octet-stream`) through untouched so multiple codecs can coexist on the same stack.
    #
    # When no `CodecMiddleware` is explicitly registered on a server or client stack, Leopard temporarily
    # auto-attaches this middleware for backwards compatibility and emits a one-time deprecation warning.
    #
    # When `strict: true` is configured, malformed JSON is rejected on server requests and client `Success`
    # responses only; `Failure(Client::ErrorResponse)` bodies are always decoded leniently (keeping the raw
    # string on parse failure) so the original error `code` and `description` are never masked.
    class JsonMiddleware < CodecMiddleware
      # Canonical JSON media type stamped when encoding non-String payloads without an explicit `Content-Type`.
      MEDIA_TYPE = 'application/json'

      # One-time deprecation warning emitted when Leopard falls back to implicit JSON without an explicit codec.
      DEPRECATION_WARNING = '[DEPRECATION] Implicit JSON encoding/decoding without an explicit CodecMiddleware ' \
                            'is deprecated and will be removed in Leopard 1.0.0. ' \
                            'Register `use Rubyists::Leopard::JsonMiddleware` (or another CodecMiddleware) explicitly.'

      @deprecation_mutex = Mutex.new
      @deprecation_warned = {}

      # Returns `stack` unchanged when any codec is registered, or prepends {JsonMiddleware} outermost with a warning.
      #
      # @param stack [Array] Registered server middleware entries (`NatsApiServer.middleware`).
      # @param logger [#warn, nil] Logger used for the one-time deprecation warning.
      #
      # @return [Array]
      def self.resolve_server_stack(stack, logger: nil)
        return stack if Middleware.codec_registered?(stack)

        warn_implicit_default!(:server, logger:)
        [[self, [], {}, nil], *stack]
      end

      # Returns `stack` unchanged when any codec is registered, or appends {JsonMiddleware} innermost with a warning.
      #
      # @param stack [Array] Registered client middleware entries (`Client#middleware`).
      # @param logger [#warn, nil] Logger used for the one-time deprecation warning.
      #
      # @return [Array]
      def self.resolve_client_stack(stack, logger: nil)
        return stack if Middleware.codec_registered?(stack)

        warn_implicit_default!(:client, logger:)
        [*stack, [self, [], {}, nil]]
      end

      # Emits {DEPRECATION_WARNING} once per process for `scope` (`:server` or `:client`).
      #
      # @param scope [Symbol] Stack scope (`:server` or `:client`).
      # @param logger [#warn, nil] Optional logger (falls back to `Rubyists::Leopard.logger`).
      #
      # @return [void]
      def self.warn_implicit_default!(scope, logger: nil)
        should_warn = @deprecation_mutex.synchronize do
          next false if @deprecation_warned[scope]

          @deprecation_warned[scope] = true
        end
        return unless should_warn

        target = logger || (Rubyists::Leopard.respond_to?(:logger) ? Rubyists::Leopard.logger : nil)
        target.warn(DEPRECATION_WARNING) if target.respond_to?(:warn)
      end

      # Clears recorded one-time deprecation warning state (intended for tests).
      #
      # @return [void]
      def self.reset_deprecation_warnings!
        @deprecation_mutex.synchronize { @deprecation_warned.clear }
      end

      # Initializes the JSON codec middleware.
      #
      # @param app [#call] Next application in the middleware stack.
      # @param options [Hash] Configuration hash (`:strict`, `:symbolize_names`).
      # @param kwargs [Hash] Keyword options merged over `options`.
      #
      # @return [void]
      def initialize(app, options = {}, **kwargs)
        super
        @strict = @options.fetch(:strict, false)
        @symbolize_names = @options.fetch(:symbolize_names, false)
      end

      # Decodes inbound JSON and encodes outbound JSON on server or client stacks.
      #
      # @param env [MessageWrapper, Client::Request] Server message wrapper or outbound client request.
      #
      # @return [Dry::Monads::Result]
      def call(env) = client_request?(env) ? call_client(env) : call_server(env)

      # Decodes a fetched client reply (`Success(Response)` / `Failure(ErrorResponse)`) without outbound encoding.
      #
      # @param result [Dry::Monads::Result] Fetched reply result.
      #
      # @return [Dry::Monads::Result]
      def decode_response(result) = decode_client_result(result)

      private

      # Reports whether `env` is a {Client::Request} rather than a server message wrapper.
      #
      # @param env [Object] Middleware envelope.
      #
      # @return [Boolean]
      def client_request?(env) = !!(defined?(Client::Request) && env.is_a?(Client::Request))

      # Decodes inbound JSON onto `wrapper.data` and JSON-encodes non-String `Success` results on the server stack.
      #
      # @param wrapper [MessageWrapper] Wrapped inbound NATS message.
      #
      # @return [Dry::Monads::Result]
      def call_server(wrapper)
        if json_content_type?(wrapper)
          err = decode_server_input(wrapper)
          return err if err
        end

        @app.call(wrapper).fmap { |value| encode_server_output(wrapper, value) }
      end

      # Parses `wrapper.data` as JSON into `wrapper.data`, rejecting on parse errors when `strict: true`.
      #
      # @param wrapper [MessageWrapper] Wrapped inbound NATS message.
      #
      # @return [Dry::Monads::Failure, nil] Terminal rejection when `strict: true` and parsing fails, else `nil`.
      def decode_server_input(wrapper)
        raw = server_input_body(wrapper)
        return nil unless raw.is_a?(String) && !raw.empty?

        wrapper.data = JSON.parse(raw, symbolize_names: @symbolize_names)
        nil
      rescue JSON::ParserError => e
        @strict ? reject("Invalid JSON payload: #{e.message}") : nil
      end

      # Extracts the current inbound payload from `wrapper.data` so outer middleware transforms (e.g. gunzip) are respected.
      #
      # @param wrapper [Object] Candidate server wrapper.
      #
      # @return [Object, nil]
      def server_input_body(wrapper)
        wrapper.data if wrapper.respond_to?(:data=) && wrapper.respond_to?(:data)
      end

      # Serializes a non-String `Success` payload to JSON and stamps `Content-Type: application/json` when omitted.
      #
      # @param wrapper [MessageWrapper] Wrapped inbound NATS message.
      # @param value [Object] Handler `Success` payload.
      #
      # @return [Object] JSON string or untouched value.
      def encode_server_output(wrapper, value)
        return value if value.is_a?(String) || !json_content_type?(wrapper.reply_headers)

        set_content_type(wrapper, MEDIA_TYPE) if content_type(wrapper.reply_headers).to_s.strip.empty?
        JSON.generate(value)
      end

      # Encodes non-String outbound `request.payload` to JSON and decodes JSON response bodies on the client stack.
      #
      # @param request [Client::Request] Outbound client request.
      #
      # @return [Dry::Monads::Result]
      def call_client(request)
        encode_client_request(request)
        decode_client_result(@app.call(request))
      end

      # Serializes non-String outbound client payloads when `Content-Type` is omitted or JSON.
      #
      # @param request [Client::Request] Outbound client request.
      #
      # @return [void]
      def encode_client_request(request)
        return unless json_content_type?(request) && !request.payload.nil? && !request.payload.is_a?(String)

        request.payload = JSON.generate(request.payload)
        set_content_type(request, MEDIA_TYPE) if content_type(request).to_s.strip.empty?
      end

      # Decodes JSON response or error bodies returned by downstream client middleware / {Client::Dispatcher}.
      #
      # @param result [Dry::Monads::Result] `Success(Response)` or `Failure(ErrorResponse)`.
      #
      # @return [Dry::Monads::Result]
      def decode_client_result(result)
        return decode_client_response(result) if result.success?

        decode_client_error(result)
      end

      # Decodes a `Success(Response)` body when `Content-Type` is JSON or omitted and `data` is a non-empty `String`.
      #
      # @param result [Dry::Monads::Success] Successful client result.
      #
      # @return [Dry::Monads::Result]
      def decode_client_response(result)
        res = result.value!
        return result unless decodable_envelope?(res)

        Success(res.with(data: JSON.parse(res.data, symbolize_names: @symbolize_names)))
      rescue JSON::ParserError => e
        @strict ? client_decode_failure(res, e) : result
      end

      # Builds a client `Failure(Client::ErrorResponse)` when `strict: true` rejects malformed JSON response bytes.
      #
      # @param res [Client::Response] Raw response whose body failed JSON parsing.
      # @param error [JSON::ParserError] Raised parse error.
      #
      # @return [Dry::Monads::Failure]
      def client_decode_failure(res, error)
        desc = "Invalid JSON response: #{error.message}"
        defined?(Client::ErrorResponse) ? Failure(Client::ErrorResponse.new(code: '400', description: desc, **res.to_h)) : reject(desc)
      end

      # Leniently decodes a `Failure(ErrorResponse)` body when `Content-Type` is JSON or omitted.
      #
      # @param result [Dry::Monads::Failure] Failed client result.
      #
      # @return [Dry::Monads::Failure]
      def decode_client_error(result)
        err = result.failure
        return result unless decodable_envelope?(err)

        Failure(err.with(data: JSON.parse(err.data, symbolize_names: @symbolize_names)))
      rescue JSON::ParserError
        result
      end

      # Reports whether a client response or error carries a non-empty JSON-compatible string body.
      #
      # @param env [Object] Candidate `Client::Response` or `Client::ErrorResponse`.
      #
      # @return [Boolean]
      def decodable_envelope?(env)
        env.respond_to?(:with) && env.respond_to?(:data) && json_content_type?(env) && env.data.is_a?(String) && !env.data.empty?
      end

      # Reports whether `env` omits `Content-Type` or declares a JSON media type.
      #
      # @param env [Object] Envelope responding to `#headers`.
      #
      # @return [Boolean]
      def json_content_type?(env)
        ct = content_type(env).to_s.strip
        ct.empty? || ct.downcase.include?('json')
      end
    end
  end
end
