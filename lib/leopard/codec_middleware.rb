# frozen_string_literal: true

require_relative 'middleware'

module Rubyists
  module Leopard
    # Opt-in base prototype for wire codec middlewares (e.g. JSON, Protobuf, MsgPack).
    #
    # Marks the middleware as a codec (`.codec? == true`) so Leopard can detect explicitly
    # registered codecs on server and client stacks and suppress default codec fallbacks.
    # Multiple `CodecMiddleware` entries may coexist on a stack; each should handle only
    # frames matching its `Content-Type` or configured schema and pass non-matching frames
    # through untouched unless configured otherwise.
    class CodecMiddleware < Middleware
      # Standard HTTP/NATS content-type header name.
      CONTENT_TYPE_HEADER = 'Content-Type'

      # Marks subclasses of {CodecMiddleware} as wire codec middlewares.
      #
      # @return [Boolean] Always `true`.
      def self.codec? = true

      # Decodes a fetched durable reply (`Success(Client::Response)` or `Failure(Client::ErrorResponse)`)
      # without running outbound request encoding.
      #
      # Subclasses with client-side response decoding override this hook so {Client#fetch_reply}
      # can decode stored KV replies without passing a synthetic request through `#call`.
      #
      # @param result [Dry::Monads::Result] Fetched durable reply result.
      #
      # @return [Dry::Monads::Result]
      def decode_response(result) = result

      private

      # Reads the `Content-Type` header case-insensitively from `env`.
      #
      # @param env [Object] Object responding to `#headers`, or a `Hash`.
      #
      # @return [String, nil] Header value, or `nil` when absent.
      def content_type(env) = header(env, CONTENT_TYPE_HEADER)

      # Sets the canonical `Content-Type` on a server reply or client envelope.
      #
      # @param env [Object] Object responding to `#reply_headers` or `#headers`, or a `Hash`.
      # @param value [String] Media type value (e.g. `'application/json'`, `'application/x-protobuf'`).
      #
      # @return [String, nil]
      def set_content_type(env, value) = set_header(env, CONTENT_TYPE_HEADER, value)

      # Builds a permanent (non-retryable) rejection `Failure` for malformed or unparseable frames.
      #
      # On Service API this returns the given error code and description; on JetStream it writes any
      # requested durable error reply immediately and calls `term` instead of retrying via `nak`.
      #
      # @param description [String] Human-readable rejection reason.
      # @param code [String, Integer] Error code (defaults to `'400'`).
      # @param data [Object, nil] Optional structured error payload.
      #
      # @return [Dry::Monads::Failure]
      def reject(description, code: '400', data: nil)
        payload = { code: code.to_s, description: description.to_s, terminal: true }
        payload[:data] = data unless data.nil?
        Failure(payload)
      end
    end
  end
end
