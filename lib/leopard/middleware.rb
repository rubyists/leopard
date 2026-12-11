# frozen_string_literal: true

require 'dry/monads'

module Rubyists
  module Leopard
    # Opt-in base prototype for Rack-style Leopard server and client middlewares.
    #
    # Provides `Dry::Monads[:result]` (`Success` / `Failure`), standard `@app` and `@options`
    # initialization, codec role introspection (`.codec?`), and case-insensitive header helpers
    # operating uniformly on {MessageWrapper}, {Client::Request}, {Client::Response}, or `Hash`.
    #
    # Plain duck-typed middleware classes implementing `initialize(app, ...)` and `#call(env)`
    # remain fully supported without inheriting from this class.
    #
    # Every middleware `#call(env)` must return a `Dry::Monads::Result` (`Success` or `Failure`).
    # In most cases, return the result of `@app.call(env)`, or change its value with `fmap`.
    class Middleware
      include Dry::Monads[:result]

      # Canonical spellings preserved by {#set_header} for case-sensitive NATS and Leopard wire headers.
      CANONICAL_HEADERS = {
        'nats-msg-id' => 'Nats-Msg-Id',
        'nats-expected-stream' => 'Nats-Expected-Stream',
        'nats-expected-last-msg-id' => 'Nats-Expected-Last-Msg-Id',
        'nats-expected-last-sequence' => 'Nats-Expected-Last-Sequence',
        'nats-expected-last-subject-sequence' => 'Nats-Expected-Last-Subject-Sequence',
        'nats-rollup' => 'Nats-Rollup',
        'nats-ttl' => 'Nats-TTL',
        'nats-service-error' => 'Nats-Service-Error',
        'nats-service-error-code' => 'Nats-Service-Error-Code',
        'leopard-reply-key' => 'Leopard-Reply-Key',
        'leopard-reply-bucket' => 'Leopard-Reply-Bucket',
        'leopard-reply-ttl' => 'Leopard-Reply-TTL',
        'leopard-notify-subject' => 'Leopard-Notify-Subject',
      }.freeze

      # Lowercase prefixes for per-request NATS and Leopard transport headers excluded from reply envelopes and caches.
      INTERNAL_HEADER_PREFIXES = %w[nats- leopard-reply- leopard-notify-].freeze

      # Lowercase exact names of payload-decoding response headers safe to persist in NATS KV stores.
      SAFE_RESPONSE_HEADERS = %w[content-type content-encoding].freeze

      # @!attribute [r] app
      #
      #   @return [#call] Next application or middleware in the stack.
      # @!attribute [r] options
      #
      #   @return [Hash] Configuration options passed when registering this middleware.
      attr_reader :app, :options

      # Reports whether this middleware class acts as a wire codec (`false` by default).
      #
      # @return [Boolean]
      def self.codec? = false

      # Reports whether a middleware class (or duck-typed callable) declares itself as a codec.
      #
      # @param middleware_class [Object] Candidate middleware class or object.
      #
      # @return [Boolean] `true` if `middleware_class` responds to `.codec?` and returns `true`.
      def self.codec_middleware?(middleware_class)
        middleware_class.respond_to?(:codec?) && middleware_class.codec? == true
      end

      # Reports whether any entry in a server (`NatsApiServer.middleware`) or client (`Client#middleware`) stack is a codec.
      #
      # Accepts both registered stack entries (`[klass, ...]`) and bare middleware classes.
      #
      # @param stack [Array] Registered middleware entries or middleware classes.
      #
      # @return [Boolean]
      def self.codec_registered?(stack) = Array(stack).any? { |entry| codec_middleware?(entry.is_a?(Array) ? entry.first : entry) }

      # Reports case-insensitively whether `name` is an internal per-request NATS or Leopard transport header.
      #
      # @param name [String, Symbol] Header name to inspect.
      #
      # @return [Boolean]
      def self.internal_header?(name) = INTERNAL_HEADER_PREFIXES.any? { |prefix| name.to_s.downcase.start_with?(prefix) }

      # Returns extra response header names owned by this middleware that are safe to persist in NATS KV.
      #
      # Codecs with custom schema headers override this class method (e.g. `%w[X-Msgpack-Schema]`).
      #
      # @return [Array<String>]
      def self.response_headers = [].freeze

      # Collects safe extra response header names declared via `.response_headers` on a stack or live chain.
      #
      # @param source [Array, Object] Registered middleware entries (`[[klass, ...]]`), classes, or live `@app` chain.
      #
      # @return [Array<String>]
      def self.declared_response_headers(source)
        middleware_classes_in(source).flat_map { |k| k.respond_to?(:response_headers) ? Array(k.response_headers) : [] }
          .map { |h| h.to_s.downcase }.reject { |h| h.empty? || internal_header?(h) }.uniq
      end

      # Extracts middleware classes from a registered stack array or live Rack-style `@app` chain.
      #
      # @param source [Array, Object] Stack array or middleware chain head.
      #
      # @return [Array<Class>]
      def self.middleware_classes_in(source)
        return source.map { |e| e.is_a?(Array) ? e.first : e } if source.is_a?(Array)

        classes = []
        node = source
        while node
          classes << node.class
          node = node.respond_to?(:app) ? node.app : (node.instance_variable_get(:@app) if node.instance_variable_defined?(:@app))
        end
        classes
      end

      # Reports case-insensitively whether `name` is an allowlisted response/codec header safe to persist in NATS KV.
      #
      # Permits `SAFE_RESPONSE_HEADERS` (`Content-Type`, `Content-Encoding`) plus
      # any exact names passed via `extra:` (from codec `.response_headers`), rejecting internal transport headers.
      #
      # @param name [String, Symbol] Header name to inspect.
      # @param extra [Array<String>, nil] Optional codec-declared extra safe response header names.
      #
      # @return [Boolean]
      def self.safe_response_header?(name, extra: nil)
        lower = name.to_s.downcase
        !internal_header?(lower) && (SAFE_RESPONSE_HEADERS.include?(lower) || Array(extra).any? { |h| h.to_s.casecmp?(lower) })
      end

      # Returns a new hash containing only allowlisted response/codec headers from `headers`.
      #
      # @param headers [Hash, nil] Source headers hash.
      # @param extra [Array<String>, nil] Optional codec-declared extra safe response header names.
      #
      # @return [Hash{String => Object}]
      def self.filter_safe_response_headers(headers, extra: nil)
        return {} unless headers.is_a?(Hash)

        headers.each_with_object({}) { |(k, v), acc| acc[k.to_s] = v if safe_response_header?(k, extra:) }
      end

      # Initializes a middleware wrapping `app` with optional positional hash and/or keyword options.
      #
      # @param app [#call] Next application or middleware in the stack.
      # @param options [Hash] Optional configuration hash (accepted from positional `use` calls).
      # @param kwargs [Hash] Keyword configuration options merged over `options`.
      #
      # @return [void]
      # @raise [ArgumentError] If positional `options` is not a `Hash`.
      def initialize(app, options = {}, **kwargs)
        raise ArgumentError, "Expected Hash options, got #{options.class}" unless options.is_a?(Hash)

        @app = app
        @options = options.merge(kwargs)
      end

      # Delegates to the wrapped application by default; subclasses override this to wrap execution.
      #
      # @param env [MessageWrapper, Client::Request] Inbound server wrapper or outbound client request.
      #
      # @return [Dry::Monads::Result]
      def call(env) = @app.call(env)

      # Reports whether this middleware instance acts as a wire codec.
      #
      # @return [Boolean]
      def codec? = self.class.codec?

      private

      # Reads a header value case-insensitively from `env.headers` (or a `Hash`).
      #
      # @param env [Object] Object responding to `#headers`, or a `Hash`.
      # @param name [String, Symbol] Header name to look up.
      #
      # @return [Object, nil] Header value, or `nil` when absent.
      def header(env, name)
        hdrs = headers_for(env)
        return nil unless hdrs

        target = name.to_s
        pair = hdrs.find { |k, _| k.to_s.casecmp?(target) }
        pair&.last
      end

      # Sets a header on a server wrapper's reply, a client envelope, or a `Hash`.
      # Replaces case variants and preserves canonical casing for known transport headers.
      #
      # @param env [Object] Object responding to `#reply_headers` or `#headers`, or a `Hash`.
      # @param name [String, Symbol] Header name to write.
      # @param value [Object] Header value to store.
      #
      # @return [Object, nil] Written value, or `nil` if `env` has no mutable headers hash.
      def set_header(env, name, value)
        hdrs = env.respond_to?(:reply_headers) ? env.reply_headers : headers_for(env)
        return nil unless hdrs

        delete_header(hdrs, name)
        hdrs[canonical_header_name(name)] = value
      end

      # Returns the canonical NATS/Leopard spelling for known transport headers, or `name.to_s`.
      #
      # @param name [String, Symbol] Candidate header name.
      #
      # @return [String]
      def canonical_header_name(name)
        raw = name.to_s
        CANONICAL_HEADERS[raw.downcase] || raw
      end

      # Removes any case-variant of `name` from `env.headers` (or a `Hash`).
      #
      # @param env [Object] Object responding to `#headers`, or a `Hash`.
      # @param name [String, Symbol] Header name to delete.
      #
      # @return [Object, nil] Last removed value, or `nil` when absent.
      def delete_header(env, name)
        hdrs = headers_for(env)
        return nil unless hdrs

        target = name.to_s
        matching_keys = hdrs.keys.select { |k| k.to_s.casecmp?(target) }
        matching_keys.map { |k| hdrs.delete(k) }.last
      end

      # Extracts the underlying headers hash from `env` when available.
      #
      # @param env [Object] Candidate message wrapper, request, response, or headers `Hash`.
      #
      # @return [Hash, nil]
      def headers_for(env)
        return env if env.is_a?(Hash)
        return nil unless env.respond_to?(:headers)

        hdrs = env.headers
        return hdrs if hdrs.is_a?(Hash)

        warn_non_hash_headers(hdrs) unless hdrs.nil?
        nil
      end

      # Logs a warning when an envelope exposes a non-Hash `#headers` value.
      #
      # @param hdrs [Object] Unexpected non-Hash headers value.
      #
      # @return [void]
      def warn_non_hash_headers(hdrs)
        logger = Rubyists::Leopard.respond_to?(:logger) ? Rubyists::Leopard.logger : nil
        logger.warn("Ignoring non-Hash headers (#{hdrs.class}) in #{self.class}") if logger.respond_to?(:warn)
      end
    end
  end
end
