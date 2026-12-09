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

      private

      # Reads the `Content-Type` header case-insensitively from `env`.
      #
      # @param env [Object] Object responding to `#headers`, or a `Hash`.
      #
      # @return [String, nil] Header value, or `nil` when absent.
      def content_type(env) = header(env, CONTENT_TYPE_HEADER)

      # Sets the canonical `Content-Type` header on `env`, replacing any case-variant key.
      #
      # @param env [Object] Object responding to `#headers`, or a `Hash`.
      # @param value [String] Media type value (e.g. `'application/json'`, `'application/x-protobuf'`).
      #
      # @return [String, nil]
      def set_content_type(env, value) = set_header(env, CONTENT_TYPE_HEADER, value)
    end
  end
end
