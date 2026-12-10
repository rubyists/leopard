# frozen_string_literal: true

require 'nats/client'
require 'securerandom'
require_relative 'errors'
require_relative 'settings'
require_relative 'middleware'
require_relative 'codec_middleware'
require_relative 'json_middleware'
require_relative 'transports'
require_relative 'message_wrapper'
require_relative 'client/request'
require_relative 'client/response'
require_relative 'client/wire'
require_relative 'client/reply_watcher'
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

      # @!attribute [r] client_id
      #
      #   @return [String] Unique identifier scoping this client's core-NATS durable reply notification inbox.
      # @!attribute [r] logger
      #
      #   @return [Object] Logger used for transport resolution and connection lifecycle events.
      # @!attribute [r] middleware
      #
      #   @return [Array<Array>] Registered client middleware entries.
      # @!attribute [r] prefix
      #
      #   @return [String, nil] Optional subject prefix prepended to every call.
      attr_reader :client_id, :logger, :middleware, :prefix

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
      # @option options [ReplyWatcher, nil] :reply_watcher Optional shared durable KV reply watcher.
      # @option options [String, nil] :client_id Optional client ID for this client's core-NATS reply notification inbox.
      # @option options [String] :reply_bucket ('leopard_replies') Default NATS KV bucket for durable replies.
      # @option options [Numeric] :reply_ttl (300) Default NATS KV bucket TTL in seconds for durable replies.
      # @yield [self] Optional configuration block (e.g. calling `#use`).
      #
      # @return [void]
      # @raise [ConfigurationError] If `:transport` is invalid.
      def initialize(**options)
        configure_options(options)
        setup_connection(options)
        setup_collaborators(options)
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
      def use(klass, *args, **kwargs, &block) = (@middleware << [klass, args, kwargs, block]) && self

      # Returns a scoped client view sharing the connection, cache, and middleware with a nested prefix.
      #
      # @param sub_prefix [String, Symbol] Prefix segment appended to the current prefix.
      #
      # @return [Client] Scoped client (does not close the parent connection on `#close`).
      def with_prefix(sub_prefix)
        combined = [@prefix, normalize_prefix(sub_prefix)].compact.join('.')
        self.class.new(
          client: @nc, transport: @transport, prefix: combined, headers: @headers, timeout: @timeout,
          retries: @retries, retry_delay: @retry_delay, logger: @logger, middleware: @middleware,
          resolver: @resolver, reply_watcher: @reply_watcher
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
      # @param reply [Boolean, Hash, nil] Set `true` or `{ bucket:, ttl:, key: }` to await a durable KV reply on JetStream.
      # @param options [Hash] Extra transport options (e.g. JetStream publish expectations).
      #
      # @return [Dry::Monads::Result] `Success(Response)` or `Failure(ErrorResponse)`.
      def call(subject, payload = nil, headers: {}, msg_id: nil, transport: nil, timeout: @timeout, reply: nil, **options) # rubocop:disable Metrics/ParameterLists
        full_subject = @prefix ? "#{@prefix}.#{subject}" : subject.to_s
        mode = transport.nil? ? @transport : normalize_transport!(transport)
        run_middleware(build_request(full_subject, payload, headers:, msg_id:, transport: mode, timeout:, reply:, options:))
      end

      # Reads a durable JetStream reply directly from NATS KV from any pod without needing a `client_id`.
      #
      # @param subject [String, Symbol] Target subject (prefixed by {#prefix} when set).
      # @param msg_id [String] `Nats-Msg-Id` of the original call.
      # @param bucket [String, nil] Reply KV bucket override.
      # @param key [String, nil] Explicit KV key override.
      #
      # @return [Dry::Monads::Result] `Success(Response)` or `Failure(ErrorResponse)`.
      def fetch_reply(subject, msg_id, bucket: nil, key: nil)
        full_subject = @prefix ? "#{@prefix}.#{subject}" : subject.to_s
        request = Request.new(subject: full_subject, payload: nil, headers: {}, transport: :jetstream, msg_id: msg_id.to_s)
        codecs = resolved_middleware.select { |entry| Middleware.codec_middleware?(entry.first) }
        Wire.compose_stack(codecs, ->(_) { @reply_watcher.fetch(subject: full_subject, msg_id:, bucket:, key:) }).call(request)
      end

      # Clears all cached `subject -> transport` mappings.
      #
      # @return [void]
      def clear_transport_cache! = @resolver.clear!

      # Stops owned durable reply watchers and closes the NATS connection if owned by this client.
      #
      # @return [void]
      def close
        @reply_watcher.stop if @owns_reply_watcher && @reply_watcher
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
        NATS.connect(nats_url, **DEFAULT_NATS_OPTS, **nats_opts).tap do |conn|
          conn.on_disconnect { |reason| @logger.warn 'Leopard client disconnected from NATS', reason: }
          conn.on_reconnect { @logger.info 'Leopard client reconnected to NATS', uri: conn.uri&.to_s }
          conn.on_error { |error| @logger.error 'Leopard client NATS error: ', error }
          conn.on_close { @logger.info 'Leopard client closed NATS connection' }
        end
      end

      # Initializes transport resolver and durable KV reply watcher collaborators.
      #
      # @param options [Hash] Constructor options hash.
      #
      # @return [void]
      def setup_collaborators(options)
        @resolver = options[:resolver] || TransportResolver.new(
          jetstream: -> { @nc.jetstream }, logger: @logger, resolution_ttl: options[:resolution_ttl],
        )
        @owns_reply_watcher = options[:reply_watcher].nil?
        @reply_watcher = options[:reply_watcher] || ReplyWatcher.new(
          client: @nc, client_id: options[:client_id],
          default_bucket: options.fetch(:reply_bucket, NatsJetstreamReplyStore::DEFAULT_BUCKET),
          default_ttl: options.fetch(:reply_ttl, NatsJetstreamReplyStore::DEFAULT_TTL)
        )
        @client_id = @reply_watcher.client_id
      end

      # Builds a mutable {Request} struct with merged headers and guaranteed `Nats-Msg-Id`.
      #
      # @param subject [String] Fully qualified subject.
      # @param payload [Object] Outbound payload.
      # @param headers [Hash] Per-call headers.
      # @param msg_id [String, nil] Explicit message ID override.
      # @param transport [Symbol] Resolved transport (`:service_api` or `:jetstream`).
      # @param timeout [Numeric] Call timeout in seconds.
      # @param reply [Boolean, Hash, nil] Durable reply option.
      # @param options [Hash] Extra transport options.
      #
      # @return [Request]
      def build_request(subject, payload, headers:, msg_id:, transport:, timeout:, reply:, options:) # rubocop:disable Metrics/ParameterLists
        merged = @headers.merge(headers.transform_keys(&:to_s))
        explicit_id = !msg_id.nil? || merged.key?(MessageWrapper::MSG_ID_HEADER)
        effective_id = (msg_id || merged[MessageWrapper::MSG_ID_HEADER] || SecureRandom.uuid).to_s
        merged[MessageWrapper::MSG_ID_HEADER] = effective_id
        opts = options.dup
        opts[:_reply] = @reply_watcher.attach_spec!(subject, effective_id, reply, merged, check_before_publish: explicit_id) if reply
        Request.new(subject:, payload:, headers: merged, transport:, msg_id: effective_id, timeout:, options: opts)
      end

      # Executes the composed client middleware stack around {Dispatcher}.
      #
      # @param request [Request] Outbound request.
      #
      # @return [Dry::Monads::Result]
      def run_middleware(request)
        terminal = Dispatcher.new(
          client: @nc, resolver: @resolver, reply_watcher: @reply_watcher,
          retries: @retries, retry_delay: @retry_delay
        )
        Wire.compose_stack(resolved_middleware, terminal).call(request)
      end

      # Returns the active client middleware stack, appending default {JsonMiddleware} when no codec is registered.
      #
      # @return [Array<Array>]
      def resolved_middleware = JsonMiddleware.resolve_client_stack(@middleware, logger: @logger)

      # Normalizes an optional prefix string, stripping leading/trailing dots.
      #
      # @param prefix [String, Symbol, nil] Raw prefix.
      #
      # @return [String, nil] Normalized prefix or `nil`.
      def normalize_prefix(prefix) = prefix.to_s.gsub(/\A\.+|\.+\z/, '').then { |val| val.empty? ? nil : val }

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
