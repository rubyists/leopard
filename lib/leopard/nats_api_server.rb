# frozen_string_literal: true

require 'nats/client'
require 'dry/monads'
require 'dry/configurable'
require 'concurrent'
require_relative '../leopard'
require_relative 'message_wrapper'
require_relative 'message_processor'
require_relative 'metrics_server'
require_relative 'nats_jetstream_endpoint'
require_relative 'nats_jetstream_consumer'
require_relative 'nats_request_reply_callbacks'
require_relative 'transports'

module Rubyists
  module Leopard
    # DSL and runtime integration for Leopard Service API and JetStream workers.
    module NatsApiServer
      include Dry::Monads[:result]
      extend Dry::Monads[:result]

      # Extends an including class with Leopard's DSL and worker lifecycle behavior.
      #
      # @param base [Class] The class including this module.
      #
      # @return [void]
      def self.included(base)
        base.extend(ClassMethods)
        base.include(WorkerLifecycle)
        base.include(MessageHandling)
        base.extend(Dry::Monads[:result])
        base.extend(Dry::Configurable)
        base.setting :logger, default: Rubyists::Leopard.logger, reader: true
        base.setting :request_reply_failure_log_policy, default: nil, reader: true
        base.setting :transport, default: Transports::DEFAULT
        base.setting :transport_options, default: {}
      end

      # Unified configuration for an endpoint declared with {.endpoint} or {.jetstream_endpoint}.
      Endpoint = Struct.new(:name, :subject, :queue, :group, :transport, :transport_opts, :handler, keyword_init: true)

      # Class-level worker spawning, signal trapping, and graceful shutdown helpers.
      module ServerRunner
        include MetricsServer

        # Start the NATS listener server.
        # This method connects to the NATS server and spawns multiple worker instances.
        #
        # @param nats_url [String] The URL of the NATS server to connect to.
        # @param service_opts [Hash] Options for the NATS service (optional for pure JetStream listeners).
        # @param instances [Integer] The number of instances to spawn. Defaults to 1.
        # @param blocking [Boolean] If false, does not block current thread after starting the server. Defaults to true.
        # @param transport [Symbol, String, nil] Optional runtime transport override (`:service_api` or `:jetstream`).
        #
        # @return [Concurrent::FixedThreadPool, void] The worker pool for non-blocking runs, otherwise blocks forever.
        def run(nats_url:, service_opts: {}, instances: 1, blocking: true, transport: nil)
          resolved_transport = transport.nil? ? nil : Transports.normalize(transport)
          logger.info 'Booting NATS API server...'
          workers = Concurrent::Array.new
          pool = spawn_instances(nats_url, service_opts.dup, instances, workers, blocking, transport: resolved_transport)
          logger.info 'Setting up signal trap...'
          trap_signals(workers, pool)
          start_metrics_server(workers) if ENV['LEOPARD_METRICS_PORT']
          return pool unless blocking

          sleep
        end

        private

        # Spawns multiple instances of the NATS API server.
        #
        # @param url [String] The URL of the NATS server.
        # @param opts [Hash] Options for the NATS service.
        # @param count [Integer] The number of instances to spawn.
        # @param workers [Array] The array to store worker instances.
        # @param blocking [Boolean] If false, does not block current thread after starting the server.
        # @param transport [Symbol, nil] Optional runtime transport override.
        #
        # @return [Concurrent::FixedThreadPool] The thread pool managing the worker threads.
        # @raise [ArgumentError] If `instance_args` was provided but is not a hash.
        def spawn_instances(url, opts, count, workers, blocking, transport: nil) # rubocop:disable Metrics/ParameterLists
          pool = Concurrent::FixedThreadPool.new(count)
          @instance_args = opts.delete(:instance_args) || nil
          logger.info "Building #{count} workers with options: #{opts.inspect}, instance_args: #{@instance_args}"
          raise ArgumentError, 'instance_args must be a Hash' if @instance_args && !@instance_args.is_a?(Hash)

          count.times do
            pool.post { build_worker(url, opts, workers, blocking, transport:) }
          end
          pool
        end

        # Builds a worker instance and sets it up with the NATS server.
        #
        # @param nats_url [String] The URL of the NATS server.
        # @param service_opts [Hash] Options for the NATS service.
        # @param workers [Array] The array to store worker instances.
        # @param blocking [Boolean] If true, blocks the current thread until the worker is set up.
        # @param transport [Symbol, nil] Optional runtime transport override.
        #
        # @return [void]
        def build_worker(nats_url, service_opts, workers, blocking, transport: nil)
          worker = @instance_args ? new(**@instance_args) : new
          workers << worker
          args = { nats_url:, service_opts:, transport: }
          return worker.setup_worker!(**args) if blocking

          worker.setup_worker(**args)
        end

        # Shuts down the NATS API server gracefully.
        #
        # @param workers [Array] The array of worker instances to stop.
        # @param pool [Concurrent::FixedThreadPool] The thread pool managing the worker threads.
        #
        # @return [Proc] A lambda that performs the shutdown operations.
        def shutdown(workers, pool)
          lambda do
            logger.warn 'Draining worker subscriptions...'
            workers.each(&:stop)
            logger.warn 'All workers stopped, shutting down pool...'
            pool.shutdown
            logger.warn 'Pool is shut down, waiting for termination!'
            pool.wait_for_termination
            logger.warn 'Bye bye!'
            wake_main_thread_and_exit!
          end
        end

        # Sets up signal traps for graceful shutdown of the NATS API server.
        #
        # @param workers [Array] The array of worker instances to stop on signal.
        # @param pool [Concurrent::FixedThreadPool] The thread pool managing the worker threads.
        #
        # @return [void]
        def trap_signals(workers, pool)
          return if @trapped

          %w[INT TERM QUIT].each do |sig|
            trap(sig) do
              logger.warn "Received #{sig} signal, shutting down..."
              Thread.new { shutdown(workers, pool).call }
            end
          end
          @trapped = true
        end

        # Wakes up the main thread to allow it to continue execution after the server is stopped.
        # This is useful when the server is running in a blocking mode.
        # If the main thread is not blocked, this method just exits.
        #
        # @return [void]
        def wake_main_thread_and_exit!
          Thread.main.wakeup
          exit 0
        rescue ThreadError
          exit 0
        rescue StandardError
          exit 1
        end
      end

      # Class-level DSL for defining Leopard transports, endpoints, groups, middleware, and worker startup.
      module ClassMethods
        include ServerRunner

        # Returns the configured endpoints for the service class.
        #
        # @return [Array<Endpoint>] Declared endpoints across all transports.
        def endpoints = @endpoints ||= []

        # Returns the configured JetStream endpoints projected into {NatsJetstreamEndpoint} structs.
        #
        # @return [Array<NatsJetstreamEndpoint>] Declared JetStream pull-consumer endpoints.
        def jetstream_endpoints
          endpoints.filter_map do |ep|
            next unless (ep.transport || transport) == :jetstream

            Transports::JetStream.build_endpoint(ep, groups:, default_options: config.transport_options)
          end
        end

        # Returns the configured endpoint groups for the service class.
        #
        # @return [Hash{Symbol,String => Hash}] Declared group definitions.
        def groups = @groups ||= {}

        # Returns the configured middleware stack for the service class.
        #
        # @return [Array<Array>] Middleware declarations in registration order.
        def middleware = @middleware ||= []

        # Declares or reads the default transport (`:service_api` or `:jetstream`) and optional transport defaults.
        #
        # @param name [Symbol, String, nil] Transport name (`:service_api` or `:jetstream`), or `nil` to read.
        # @param options [Hash] Optional default transport options for endpoints in this listener.
        #
        # @return [Symbol] The active canonical transport name.
        # @raise [ConfigurationError] If the transport name is unknown or `durable: false` is passed.
        def transport(name = nil, **options)
          return Transports.normalize(config.transport) if name.nil? && options.empty?

          normalized = Transports.normalize(name || config.transport)
          apply_transport_options(normalized, options)
          config.transport = normalized
        end

        # Defines an endpoint using the listener's transport unless overridden via `transport:`.
        #
        # @param name [String, Symbol] The name of the endpoint.
        # @param subject [String, Symbol, nil] The NATS subject to listen on. Defaults to the endpoint name.
        # @param queue [String, Symbol, nil] The NATS queue group to use (Service API transport). Defaults to nil.
        # @param group [String, Symbol, nil] The group this endpoint belongs to. Defaults to nil.
        # @param transport [Symbol, String, nil] Optional per-endpoint transport override (`:service_api` or `:jetstream`).
        # @param transport_opts [Hash] Additional transport-specific options (e.g. `durable:`, `stream:`, `batch:`, `consumer:`).
        # @param handler [Proc] The block that will handle incoming messages.
        # @yield [wrapper] Handles the wrapped request or JetStream message.
        # @yieldparam wrapper [MessageWrapper] The wrapped inbound NATS message.
        # @yieldreturn [Dry::Monads::Result] The handler result.
        #
        # @return [void]
        # @raise [ConfigurationError] If `transport:` is unknown or `durable: false` is passed for JetStream.
        def endpoint(name, subject: nil, queue: nil, group: nil, transport: nil, **transport_opts, &handler) # rubocop:disable Metrics/ParameterLists
          normalized = normalize_endpoint_transport(name, transport, transport_opts)
          endpoints << Endpoint.new(
            name:, subject: subject || name, queue:, group:,
            transport: normalized, transport_opts:, handler:
          )
        end

        # Define a JetStream pull consumer endpoint.
        #
        # @deprecated Use {.transport} `:jetstream` with {.endpoint}, or `endpoint(..., transport: :jetstream)`.
        #
        # @param name [String, Symbol] The name of the endpoint.
        # @param options [Hash] Legacy JetStream endpoint options.
        # @yield [wrapper] Handles the wrapped JetStream message.
        # @yieldparam wrapper [MessageWrapper] The wrapped inbound JetStream message.
        # @yieldreturn [Dry::Monads::Result] The handler result.
        #
        # @return [void]
        def jetstream_endpoint(name, **options, &)
          warn_jetstream_endpoint_deprecation(name)
          options = options.merge(durable: name.to_s) if options[:durable].nil?
          endpoint(name, transport: :jetstream, **options, &)
        end

        # Define a group for organizing endpoints.
        #
        # @param name [String, Symbol] The name of the group.
        # @param group [String, Symbol, nil] The parent group this group belongs to. Defaults to nil.
        # @param queue [String, Symbol, nil] The NATS queue group to use for this group. Defaults to nil.
        #
        # @return [void]
        def group(name, group: nil, queue: nil)
          groups[name] = { name:, parent: group, queue: }
        end

        # Use a middleware class for processing messages.
        #
        # @param klass [Class] The middleware class to use.
        # @param args [Array] Optional positional arguments to pass to the middleware class.
        # @param kwargs [Hash] Optional keyword arguments to pass to the middleware class.
        # @param block [Proc] Optional block to pass to the middleware class.
        #
        # @return [void]
        def use(klass, *args, **kwargs, &block)
          middleware << [klass, args, kwargs, block]
        end

        private

        # Validates and merges top-level transport options into `config.transport_options`.
        #
        # @param transport_name [Symbol] Normalized transport name.
        # @param options [Hash] Default options supplied to {.transport}.
        #
        # @return [void]
        def apply_transport_options(transport_name, options)
          return if options.empty?

          validate_jetstream_durable!(:transport, options[:durable]) if transport_name == :jetstream && options.key?(:durable)
          config.transport_options = Transports::JetStream.merge_options(config.transport_options, options)
        end

        # Normalizes an endpoint's transport override and validates JetStream durable settings.
        #
        # @param name [Symbol, String] Endpoint name.
        # @param transport_opt [Symbol, String, nil] Explicit per-endpoint transport override.
        # @param transport_opts [Hash] Per-endpoint transport options.
        #
        # @return [Symbol, nil] Normalized transport override or `nil`.
        def normalize_endpoint_transport(name, transport_opt, transport_opts)
          normalized = transport_opt.nil? ? nil : Transports.normalize(transport_opt)
          effective = normalized || transport
          validate_jetstream_durable!(name, transport_opts[:durable]) if effective == :jetstream && transport_opts.key?(:durable)
          normalized
        end

        # Emits a deprecation notice when the legacy {.jetstream_endpoint} DSL is called.
        #
        # @param name [Symbol, String] Endpoint name being declared.
        #
        # @return [void]
        def warn_jetstream_endpoint_deprecation(name)
          message = "[DEPRECATION] `jetstream_endpoint(#{name.inspect})` is deprecated; " \
                    'use `transport :jetstream` with `endpoint` or `endpoint(..., transport: :jetstream)` instead.'
          logger.warn message
          Kernel.warn message, uplevel: 2, category: :deprecated
        end

        # Validates that a JetStream durable option is not explicitly disabled.
        #
        # @param name [Symbol, String] Endpoint or declaration name.
        # @param durable [Object] Configured durable option value.
        #
        # @return [void]
        # @raise [ConfigurationError] If `durable` is `false`.
        def validate_jetstream_durable!(name, durable)
          NatsJetstreamEndpoint.resolve_durable_name(name:, subject: name, durable:)
        end
      end

      # Instance-side worker boot and shutdown helpers.
      module WorkerLifecycle
        # Returns the logger configured for the NATS API server.
        #
        # @return [Object] The configured logger.
        def logger = self.class.logger

        # Sets up a worker thread for the NATS listener.
        # Connects to NATS and starts only the transports required by this worker's endpoints.
        #
        # @param nats_url [String] The URL of the NATS server.
        # @param service_opts [Hash] Options for the NATS service (used when Service API endpoints are active).
        # @param transport [Symbol, String, nil] Optional runtime transport override for endpoints without an explicit transport.
        #
        # @return [void]
        def setup_worker(nats_url: 'nats://localhost:4222', service_opts: {}, transport: nil)
          initialize_worker_state
          connect_client(nats_url)
          start_transports(service_opts:, transport:)
        end

        # Sets up a worker thread for the NATS listener and blocks the current thread.
        #
        # @see #setup_worker
        # @param nats_url [String] The URL of the NATS server.
        # @param service_opts [Hash] Options for the NATS service.
        # @param transport [Symbol, String, nil] Optional runtime transport override.
        #
        # @return [void]
        def setup_worker!(nats_url: 'nats://localhost:4222', service_opts: {}, transport: nil)
          setup_worker(nats_url:, service_opts:, transport:)
          sleep
        end

        # Stops the NATS listener worker, draining active transports before closing the client connection.
        #
        # @return [void]
        def stop
          @running = false
          stop_transports
          close_client
          wake_worker
        rescue ThreadError
          nil
        end

        private

        # Captures the current thread and resets transport tracking state.
        #
        # @return [Thread] The current worker thread.
        def initialize_worker_state
          @thread = Thread.current
          @transports = []
          @service = nil
          @jetstream_consumer = nil
        end

        # Opens the NATS client connection for this worker.
        #
        # @param nats_url [String] The URL of the NATS server.
        #
        # @return [Object] The connected NATS client.
        def connect_client(nats_url)
          @client = NATS.connect(nats_url)
        end

        # Builds and starts active transport adapters, cleaning up partial startup on failure.
        #
        # @param service_opts [Hash] Service API options.
        # @param transport [Symbol, String, nil] Optional runtime default transport override.
        #
        # @return [Array<Object>] Started transport instances.
        def start_transports(service_opts:, transport:)
          partition_endpoints(transport).each do |transport_name, eps|
            start_and_register_transport(transport_name, build_transport(transport_name, eps, service_opts:))
          end
          @transports
        rescue StandardError
          stop_transports
          raise
        end

        # Starts one transport adapter, stopping it immediately if startup fails partway through.
        #
        # @param transport_name [Symbol] Canonical transport name.
        # @param adapter [Object] Transport adapter instance.
        #
        # @return [void]
        def start_and_register_transport(transport_name, adapter)
          adapter.start
          register_transport(transport_name, adapter)
        rescue StandardError
          adapter.stop
          raise
        end

        # Partitions class endpoints by their resolved transport name.
        #
        # @param runtime_transport [Symbol, String, nil] Optional runtime transport override.
        #
        # @return [Hash{Symbol => Array<Endpoint>}] Non-empty endpoint lists keyed by transport symbol.
        def partition_endpoints(runtime_transport)
          default_transport = runtime_transport.nil? ? self.class.transport : Transports.normalize(runtime_transport)
          self.class.endpoints.dup.group_by { |ep| ep.transport || default_transport }
        end

        # Instantiates the transport adapter for a given transport key and endpoint subset.
        #
        # @param transport_name [Symbol] Canonical transport name (`:service_api` or `:jetstream`).
        # @param endpoints [Array<Endpoint>] Endpoints assigned to this transport.
        # @param service_opts [Hash] Service API options.
        #
        # @return [Object] Configured transport adapter instance.
        def build_transport(transport_name, endpoints, service_opts:)
          klass = Transports.fetch(transport_name)
          return build_service_api_transport(klass, endpoints, service_opts) if transport_name == :service_api

          build_jetstream_transport(klass, endpoints)
        end

        # Instantiates the NATS Service API transport adapter.
        #
        # @param klass [Class] Service API transport class.
        # @param endpoints [Array<Endpoint>] Endpoints bound to Service API.
        # @param service_opts [Hash] Service API options.
        #
        # @return [Transports::ServiceApi] Configured Service API adapter.
        def build_service_api_transport(klass, endpoints, service_opts)
          klass.new(
            client: @client,
            endpoints:,
            groups: self.class.groups.dup,
            service_opts:,
            service_name: default_service_name,
            process_message: method(:process_transport_message),
            callbacks: request_reply_callbacks,
          )
        end

        # Instantiates the durable JetStream transport adapter.
        #
        # @param klass [Class] JetStream transport class.
        # @param endpoints [Array<Endpoint>] Endpoints bound to JetStream.
        #
        # @return [Transports::JetStream] Configured JetStream adapter.
        def build_jetstream_transport(klass, endpoints)
          klass.new(
            client: @client, endpoints:, groups: self.class.groups.dup,
            process_message: method(:process_transport_message), logger:,
            default_options: self.class.config.transport_options,
            consumer_class: jetstream_consumer_class, thread_factory:,
            extra_response_headers: Middleware.declared_response_headers(self.class.middleware)
          )
        end

        # Records an active transport and exposes legacy `@service`/`@jetstream_consumer` ivars.
        #
        # @param transport_name [Symbol] Canonical transport name.
        # @param adapter [Object] Started transport adapter.
        #
        # @return [void]
        def register_transport(transport_name, adapter)
          @transports << adapter
          @service = adapter.service if transport_name == :service_api
          @jetstream_consumer = adapter.consumer if transport_name == :jetstream
        end

        # Returns the default NATS Service API name derived from the worker class name.
        #
        # @return [String] Dot-delimited class name.
        def default_service_name
          (self.class.name || 'LeopardService').split('::').join('.')
        end

        # Stops all started transports in reverse registration order.
        #
        # @return [void]
        def stop_transports
          @transports&.reverse_each(&:stop)
        end

        # Closes the worker's NATS client connection after all transports have drained.
        #
        # @return [void]
        def close_client
          @client&.close
        end

        # Wakes the worker thread if it is blocked.
        #
        # @return [Thread, nil] The awakened worker thread, if present.
        def wake_worker
          @thread&.wakeup
        end

        # Returns the JetStream consumer coordinator class for this worker.
        #
        # @return [Class] The JetStream consumer implementation class.
        def jetstream_consumer_class
          NatsJetstreamConsumer
        end

        # Returns the thread factory used for JetStream consumer and heartbeat loops.
        #
        # @return [Class] The thread factory class.
        def thread_factory
          Thread
        end
      end

      # Message execution helpers shared by request/reply and JetStream transports.
      module MessageHandling
        # Returns the logger configured for the NATS API server.
        #
        # @return [Object] The configured logger.
        def logger = self.class.logger

        private

        # Processes a raw transport message through Leopard's middleware and callback pipeline.
        #
        # @param raw_msg [Object] The raw NATS transport message.
        # @param handler [Proc] The endpoint handler block.
        # @param callbacks [Hash{Symbol => #call}] Transport callbacks keyed by outcome.
        #
        # @return [Object] The transport-specific callback result.
        def process_transport_message(raw_msg, handler, callbacks)
          message_processor.process(raw_msg, handler, callbacks)
        end

        # Returns the callback helper for request/reply endpoints.
        #
        # @return [NatsRequestReplyCallbacks] The request/reply callback helper.
        def request_reply_callbacks
          @request_reply_callbacks ||= NatsRequestReplyCallbacks.new(
            logger:,
            failure_log_policy: self.class.request_reply_failure_log_policy,
          )
        end

        # Returns the memoized message processor for this worker instance.
        #
        # @return [MessageProcessor] The shared message processor.
        def message_processor
          @message_processor ||= MessageProcessor.new(
            wrapper_factory: MessageWrapper.method(:new),
            middleware: method(:resolved_middleware),
            execute_handler: method(:execute_handler),
            logger:,
          )
        end

        # Returns the active server middleware stack, prepending default {JsonMiddleware} when no codec is registered.
        #
        # @return [Array<Array>]
        def resolved_middleware = JsonMiddleware.resolve_server_stack(self.class.middleware, logger:)

        # Executes an endpoint handler within the worker instance context.
        #
        # @param wrapper [MessageWrapper] The wrapped transport message.
        # @param handler [Proc] The endpoint handler block.
        #
        # @return [Dry::Monads::Result] The handler result.
        def execute_handler(wrapper, handler)
          instance_exec(wrapper, &handler)
        end
      end
    end
  end
end
