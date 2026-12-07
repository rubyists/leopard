# frozen_string_literal: true

require 'nats/client'
require 'securerandom'
require_relative 'errors'
require_relative 'settings'
require_relative 'transports'
require_relative 'message_wrapper'
require_relative 'client/request'
require_relative 'client/response'
require_relative 'client/transport_resolver'
require_relative 'client/dispatcher'

module Rubyists
  module Leopard
    # Drop-in Leopard client with subject-derived `:jetstream` / `:service_api` transports,
    # automatic `Nats-Msg-Id` headers, Rack-style middleware, and long-running NATS reconnects.
    class Client
      # Supported transport modes (`:auto` derives `:jetstream` vs `:service_api` per subject).
      TRANSPORT_MODES = %i[auto service_api jetstream].freeze

      # Default request/publish timeout in seconds.
      DEFAULT_TIMEOUT = 5

      # Default NATS connection options for long-running clients (unlimited reconnect attempts).
      DEFAULT_NATS_OPTS = { reconnect: true, max_reconnect_attempts: -1 }.freeze

      # Error codes that trigger self-healing transport cache invalidation in `:auto` mode.
      MIGRATION_ERROR_CODES = %i[no_responders no_stream_response].freeze

      # @!attribute [r] logger
      #
      #   @return [Object] Logger used for transport resolution and connection lifecycle events.
      # @!attribute [r] middleware
      #
      #   @return [Array<Array>] Registered client middleware entries.
      # @!attribute [r] prefix
      #
      #   @return [String, nil] Optional subject prefix prepended to every call.
      attr_reader :logger, :middleware, :prefix

      # Connects a client, yields it to a block, and ensures `#close` on exit.
      #
      # @yield [client] Connected {Client} instance.
      #
      # @return [Object] Return value of the block.
      def self.connect(**, &)
        client = new(**)
        yield client
      ensure
        client&.close
      end

      # Builds a Leopard client with an owned long-running NATS connection or a borrowed `NATS::Client`.
      #
      # @param options [Hash] Client configuration options.
      # @option options [String] :nats_url ('nats://localhost:4222') NATS URL when creating an owned connection.
      # @option options [NATS::Client, nil] :client Existing `NATS::Client` to borrow (not closed on `#close`).
      # @option options [Symbol, String] :transport (:auto) Transport mode (`:auto`, `:service_api`, or `:jetstream`).
      # @option options [String, Symbol, nil] :prefix Optional dot-delimited subject prefix.
      # @option options [Hash] :headers ({}) Default headers merged onto every call.
      # @option options [Numeric] :timeout (5) Default request/publish timeout in seconds.
      # @option options [Integer] :retries (0) Retries on transient timeout/IO errors reusing `Nats-Msg-Id`.
      # @option options [Numeric] :retry_delay (0.1) Seconds between retries.
      # @option options [Numeric, false, nil] :resolution_ttl (nil) Transport cache TTL (`nil` = forever).
      # @option options [Hash] :nats_opts ({}) Extra options forwarded to `NATS.connect`.
      # @option options [Object] :logger (Rubyists::Leopard.logger) Logger for connection and resolution events.
      # @option options [Array] :middleware ([]) Initial middleware stack.
      # @option options [TransportResolver, nil] :resolver Optional pre-built transport resolver.
      # @yield [self] Optional configuration block (e.g. calling `#use`).
      #
      # @return [void]
      # @raise [ConfigurationError] If `:transport` is invalid.
      def initialize(**options)
        configure_options(options)
        setup_connection(options)
        resolver_opts = { jetstream: -> { @nc.jetstream }, logger: @logger, resolution_ttl: options.fetch(:resolution_ttl, nil) }
        @resolver = options[:resolver] || TransportResolver.new(**resolver_opts)
        yield self if block_given?
      end

      # Registers a Rack-style client middleware wrapping outbound {Request}s and inbound results.
      #
      # @param klass [Class] Middleware class accepting `(app, *args, **kwargs, &block)`.
      # @param args [Array] Positional arguments for the middleware.
      # @param kwargs [Hash] Keyword arguments for the middleware.
      # @param block [Proc, nil] Optional block for the middleware.
      #
      # @return [self]
      def use(klass, *args, **kwargs, &block)
        @middleware << [klass, args, kwargs, block]
        self
      end

      # Returns a scoped client view sharing the connection, cache, and middleware with a nested prefix.
      #
      # @param sub_prefix [String, Symbol] Prefix segment appended to the current prefix.
      #
      # @return [Client] Scoped client (does not close the parent connection on `#close`).
      def with_prefix(sub_prefix)
        combined = [@prefix, normalize_prefix(sub_prefix)].compact.join('.')
        self.class.new(
          client: @nc, transport: @transport, prefix: combined, headers: @headers, timeout: @timeout,
          retries: @retries, retry_delay: @retry_delay, logger: @logger, middleware: @middleware, resolver: @resolver
        )
      end

      # Calls a NATS subject using its auto-derived or explicit transport and returns a `Dry::Monads::Result`.
      #
      # @param subject [String, Symbol] Target subject (prefixed by {#prefix} when set).
      # @param payload [Object] Request/event payload (serialized as JSON unless already a `String`).
      # @param headers [Hash] Per-call headers merged over default headers.
      # @param msg_id [String, nil] Explicit `Nats-Msg-Id` deduplication header (UUID generated when omitted).
      # @param transport [Symbol, String, nil] Optional per-call transport override (`:auto`, `:service_api`, `:jetstream`).
      # @param timeout [Numeric] Per-call timeout in seconds.
      # @param options [Hash] Extra transport options (e.g. JetStream publish expectations).
      #
      # @return [Dry::Monads::Result] `Success(Response)` or `Failure(ErrorResponse)`.
      def call(subject, payload = nil, headers: {}, msg_id: nil, transport: nil, timeout: @timeout, **options) # rubocop:disable Metrics/ParameterLists
        full_subject = @prefix ? "#{@prefix}.#{subject}" : subject.to_s
        mode = transport.nil? ? @transport : normalize_transport!(transport)
        resolved = mode == :auto ? @resolver.resolve(full_subject) : mode
        request = build_request(full_subject, payload, headers:, msg_id:, transport: resolved, timeout:, options:)
        execute_with_migration_fallback(request, mode)
      end

      # Clears all cached `subject -> transport` mappings.
      #
      # @return [void]
      def clear_transport_cache!
        @resolver.clear!
      end

      # Closes the NATS connection if this client owns it (borrowed connections are left open).
      #
      # @return [void]
      def close
        @nc.close if @owns_connection && @nc && !@nc.closed?
      end

      private

      # Extracts and validates client configuration options.
      #
      # @param options [Hash] Constructor options hash.
      #
      # @return [void]
      def configure_options(options)
        @logger = options.fetch(:logger, Rubyists::Leopard.logger)
        @transport = normalize_transport!(options.fetch(:transport, :auto))
        @prefix = normalize_prefix(options[:prefix])
        @headers = (options[:headers] || {}).transform_keys(&:to_s)
        @timeout = options.fetch(:timeout, DEFAULT_TIMEOUT)
        @retries = options.fetch(:retries, 0)
        @retry_delay = options.fetch(:retry_delay, 0.1)
        @middleware = (options[:middleware] || []).dup
      end

      # Initializes either a borrowed `NATS::Client` or an owned long-running connection.
      #
      # @param options [Hash] Constructor options hash.
      #
      # @return [void]
      def setup_connection(options)
        @owns_connection = options[:client].nil?
        @nc = options[:client] || connect_owned_client(options.fetch(:nats_url, 'nats://localhost:4222'), options[:nats_opts] || {})
      end

      # Opens an owned `NATS::Client` configured for unlimited reconnects and lifecycle logging.
      #
      # @param nats_url [String] Target NATS server URL.
      # @param nats_opts [Hash] Optional user overrides for `NATS.connect`.
      #
      # @return [NATS::Client] Connected NATS client.
      def connect_owned_client(nats_url, nats_opts)
        conn = NATS.connect(nats_url, **DEFAULT_NATS_OPTS, **nats_opts)
        attach_lifecycle_callbacks(conn)
        conn
      end

      # Attaches SemanticLogger callbacks for disconnect, reconnect, error, and close events.
      #
      # @param conn [NATS::Client] Owned NATS client.
      #
      # @return [void]
      def attach_lifecycle_callbacks(conn)
        conn.on_disconnect { |reason| @logger.warn 'Leopard client disconnected from NATS', reason: }
        conn.on_reconnect { @logger.info 'Leopard client reconnected to NATS', uri: conn.uri&.to_s }
        conn.on_error { |error| @logger.error 'Leopard client NATS error: ', error }
        conn.on_close { @logger.info 'Leopard client closed NATS connection' }
      end

      # Builds a mutable {Request} struct with merged headers and guaranteed `Nats-Msg-Id`.
      #
      # @param subject [String] Fully qualified subject.
      # @param payload [Object] Outbound payload.
      # @param headers [Hash] Per-call headers.
      # @param msg_id [String, nil] Explicit message ID override.
      # @param transport [Symbol] Resolved transport (`:service_api` or `:jetstream`).
      # @param timeout [Numeric] Call timeout in seconds.
      # @param options [Hash] Extra transport options.
      #
      # @return [Request]
      def build_request(subject, payload, headers:, msg_id:, transport:, timeout:, options:) # rubocop:disable Metrics/ParameterLists
        merged = @headers.merge(headers.transform_keys(&:to_s))
        effective_id = (msg_id || merged[MessageWrapper::MSG_ID_HEADER] || SecureRandom.uuid).to_s
        merged[MessageWrapper::MSG_ID_HEADER] = effective_id
        Request.new(subject:, payload:, headers: merged, transport:, msg_id: effective_id, timeout:, options:)
      end

      # Runs middleware + dispatch, re-resolving once if an auto-resolved subject migrated transports.
      #
      # @param request [Request] Prepared outbound request.
      # @param mode [Symbol] Requested mode (`:auto`, `:service_api`, or `:jetstream`).
      #
      # @return [Dry::Monads::Result]
      def execute_with_migration_fallback(request, mode)
        result = run_middleware(request)
        return result unless mode == :auto && result.failure? && MIGRATION_ERROR_CODES.include?(result.failure.code)

        re_resolved = @resolver.re_resolve(request.subject, previous: request.transport, reason: result.failure.code.to_s)
        return result unless re_resolved

        request.transport = re_resolved
        run_middleware(request)
      end

      # Executes the composed client middleware stack around {Dispatcher}.
      #
      # @param request [Request] Outbound request.
      #
      # @return [Dry::Monads::Result]
      def run_middleware(request)
        terminal = Dispatcher.new(client: @nc, retries: @retries, retry_delay: @retry_delay)
        stack = @middleware.reverse_each.reduce(terminal) do |app, (klass, args, kwargs, blk)|
          kwargs.empty? ? klass.new(app, *args, &blk) : klass.new(app, *args, **kwargs, &blk)
        end
        stack.call(request)
      end

      # Normalizes an optional prefix string, stripping leading/trailing dots.
      #
      # @param prefix [String, Symbol, nil] Raw prefix.
      #
      # @return [String, nil] Normalized prefix or `nil`.
      def normalize_prefix(prefix)
        prefix.to_s.gsub(/\A\.+|\.+\z/, '').then { |val| val.empty? ? nil : val }
      end

      # Validates and normalizes a client transport mode.
      #
      # @param mode [Symbol, String] Candidate transport mode.
      #
      # @return [Symbol] Canonical transport symbol.
      # @raise [ConfigurationError] If the mode is unsupported.
      def normalize_transport!(mode)
        sym = mode.respond_to?(:to_sym) ? mode.to_sym : nil
        return sym if TRANSPORT_MODES.include?(sym)

        raise ConfigurationError, "Unknown client transport: #{mode.inspect}. Supported: #{TRANSPORT_MODES.join(', ')}"
      end
    end
  end
end
