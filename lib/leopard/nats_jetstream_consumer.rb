# frozen_string_literal: true

require_relative 'errors'
require_relative 'nats_jetstream_callbacks'
require_relative 'nats_jetstream_endpoint'
require_relative 'nats_jetstream_heartbeat'

module Rubyists
  module Leopard
    # Coordinates JetStream pull subscriptions and dispatches fetched messages through Leopard.
    class NatsJetstreamConsumer
      # Consumer configuration keys Leopard owns and will not allow endpoint overrides to replace.
      PROTECTED_CONSUMER_KEYS = %i[durable_name filter_subject ack_policy].freeze

      # @!attribute [r] subscriptions
      #
      #   @return [Array<Object>] Active JetStream pull subscriptions.
      # @!attribute [r] threads
      #
      #   @return [Array<Thread>] Consumer loop threads for each endpoint.
      attr_reader :subscriptions, :threads

      # Builds a pull-consumer coordinator for one Leopard worker.
      #
      # @param jetstream [Object] JetStream client used to manage consumers and subscriptions.
      # @param endpoints [Array<NatsJetstreamEndpoint>] JetStream endpoint definitions for this worker.
      # @param logger [#error] Logger used for loop failures.
      # @param process_message [#call] Callable that processes a raw JetStream message through Leopard.
      # @param dependencies [Hash{Symbol => Object}] Optional collaborators for callback and thread creation.
      # @option dependencies [Class] :callback_builder (NatsJetstreamCallbacks) Builder for transport callbacks.
      # @option dependencies [Class] :heartbeat_class (NatsJetstreamHeartbeat) Per-message heartbeat helper class.
      # @option dependencies [Class] :thread_factory (Thread) Thread-like factory used to spawn consumer loops.
      #
      # @return [void]
      def initialize(jetstream:, endpoints:, logger:, process_message:, **dependencies)
        @jetstream = jetstream
        @endpoints = endpoints
        @logger = logger
        @process_message = process_message
        @callbacks = dependencies.fetch(:callback_builder, NatsJetstreamCallbacks).new(logger:)
        @heartbeat_class = dependencies.fetch(:heartbeat_class, NatsJetstreamHeartbeat)
        @thread_factory = dependencies.fetch(:thread_factory, Thread)
        @subscriptions = []
        @threads = []
        @running = false
      end

      # Starts one pull-consumer loop per configured endpoint.
      #
      # @return [void]
      def start
        @running = true
        @endpoints.each { |endpoint| start_endpoint(endpoint) }
      end

      # Drains in-flight messages by stopping new fetches, waiting for active consumer threads
      # to finish processing and acknowledging, and then unsubscribing pull subscriptions.
      #
      # @return [void]
      def stop
        @running = false
        threads.each(&:join)
        subscriptions.each(&:unsubscribe)
      end

      private

      # Starts a consumer loop for one endpoint.
      #
      # @param endpoint [NatsJetstreamEndpoint] The endpoint configuration to consume.
      #
      # @return [void]
      def start_endpoint(endpoint)
        subscription = build_subscription(endpoint)
        subscriptions << subscription
        threads << @thread_factory.new { consume_endpoint(subscription, endpoint) }
      rescue StandardError => e
        @logger.error "JetStream endpoint #{endpoint.name} failed to start: ", e
        raise
      end

      # Creates a pull subscription for the endpoint (durable-only for now; isolated for future consumer modes).
      #
      # @param endpoint [NatsJetstreamEndpoint] The endpoint configuration to subscribe to.
      #
      # @return [Object] The JetStream pull subscription.
      def build_subscription(endpoint)
        build_durable_subscription(endpoint)
      end

      # Creates a durable pull subscription for an endpoint, resolving the stream from the subject when omitted.
      #
      # @param endpoint [NatsJetstreamEndpoint] The endpoint configuration to subscribe to.
      #
      # @return [Object] The JetStream pull subscription.
      def build_durable_subscription(endpoint)
        durable = resolved_durable_name(endpoint)
        subject = resolved_subject(endpoint)
        config = consumer_config(endpoint)
        return subscribe_explicit_stream(endpoint.stream, subject, durable, config) if endpoint.stream

        @jetstream.pull_subscribe(subject, durable, config:)
      end

      # Ensures a durable consumer exists on an explicitly specified stream and binds a pull subscription to it.
      #
      # @param stream [String] Explicit JetStream stream name.
      # @param subject [String] JetStream filter subject.
      # @param durable [String] Durable consumer name.
      # @param config [Hash] Consumer configuration used when creating a missing consumer.
      #
      # @return [Object] The JetStream pull subscription.
      def subscribe_explicit_stream(stream, subject, durable, config)
        ensure_consumer(stream, durable, config)
        @jetstream.pull_subscribe(subject, durable, stream:)
      end

      # Verifies that the durable consumer exists on the target stream, creating it if missing.
      #
      # @param stream [String] Explicit JetStream stream name.
      # @param durable [String] Durable consumer name.
      # @param config [Hash] Consumer configuration for creation.
      #
      # @return [Object] Consumer info from JetStream.
      def ensure_consumer(stream, durable, config)
        @jetstream.consumer_info(stream, durable)
      rescue NATS::JetStream::Error::NotFound
        @jetstream.add_consumer(stream, config)
      end

      # Resolves the durable name for an endpoint using {NatsJetstreamEndpoint.resolve_durable_name}.
      #
      # @param endpoint [NatsJetstreamEndpoint] The endpoint configuration to inspect.
      #
      # @return [String] Validated durable consumer name.
      def resolved_durable_name(endpoint)
        NatsJetstreamEndpoint.resolve_durable_name(name: endpoint.name, subject: endpoint.subject, durable: endpoint.durable)
      end

      # Resolves the JetStream subject string for an endpoint.
      #
      # @param endpoint [NatsJetstreamEndpoint] The endpoint configuration to inspect.
      #
      # @return [String] Subject string for subscription and consumer filtering.
      def resolved_subject(endpoint)
        (endpoint.subject || endpoint.name).to_s
      end

      # Builds the JetStream consumer configuration for an endpoint.
      #
      # @param endpoint [NatsJetstreamEndpoint] The endpoint configuration to translate.
      #
      # @return [Hash] Consumer configuration accepted by `add_consumer` and `pull_subscribe`.
      def consumer_config(endpoint)
        {
          durable_name: resolved_durable_name(endpoint),
          filter_subject: resolved_subject(endpoint),
          ack_policy: 'explicit',
        }.merge(safe_consumer_options(endpoint))
      end

      # Removes Leopard-managed consumer keys from optional user consumer overrides.
      #
      # @param endpoint [NatsJetstreamEndpoint] The endpoint configuration to inspect.
      #
      # @return [Hash] Consumer overrides excluding protected keys required by Leopard.
      def safe_consumer_options(endpoint)
        options = endpoint.consumer.respond_to?(:to_h) ? endpoint.consumer.to_h : (endpoint.consumer || {})
        options.reject { |key, _value| PROTECTED_CONSUMER_KEYS.include?(key.to_sym) }
      end

      # Repeatedly fetches and processes batches for one endpoint while the consumer is running.
      #
      # @param subscription [Object] Pull subscription for the endpoint.
      # @param endpoint [NatsJetstreamEndpoint] The endpoint configuration being consumed.
      #
      # @return [void]
      def consume_endpoint(subscription, endpoint)
        while @running
          begin
            consume_batch(subscription, endpoint)
          rescue NATS::Timeout
            next if @running
          rescue StandardError => e
            @logger.error "JetStream endpoint #{endpoint.name} loop error: ", e
            break unless @running
          end
        end
      end

      # Fetches one batch from JetStream and processes each message under a synchronized heartbeat.
      #
      # @param subscription [Object] Pull subscription for the endpoint.
      # @param endpoint [NatsJetstreamEndpoint] The endpoint configuration being consumed.
      #
      # @return [void]
      def consume_batch(subscription, endpoint)
        subscription.fetch(endpoint.batch, timeout: endpoint.fetch_timeout).each do |raw_msg|
          process_jetstream_message(raw_msg, endpoint)
        end
      end

      # Dispatches a single raw JetStream message with an active `in_progress` heartbeat.
      #
      # @param raw_msg [Object] Raw JetStream message.
      # @param endpoint [NatsJetstreamEndpoint] The endpoint configuration being consumed.
      #
      # @return [Object] Result returned by `@process_message`.
      def process_jetstream_message(raw_msg, endpoint)
        heartbeat = @heartbeat_class.new(
          raw_msg:,
          interval: @heartbeat_class.interval_for(endpoint),
          logger: @logger,
          thread_factory: @thread_factory,
        )
        heartbeat.run do |guard|
          @process_message.call(raw_msg, endpoint.handler, @callbacks.callbacks_for(endpoint, heartbeat: guard))
        end
      end
    end
  end
end
