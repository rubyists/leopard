# frozen_string_literal: true

require_relative 'errors'
require_relative 'nats_jetstream_callbacks'
require_relative 'nats_jetstream_endpoint'
require_relative 'nats_jetstream_heartbeat'
require_relative 'nats_jetstream_reply_store'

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
      # @option dependencies [NatsJetstreamReplyStore, nil] :reply_store Optional durable KV reply store.
      # @option dependencies [Class] :thread_factory (Thread) Thread-like factory used to spawn consumer loops.
      #
      # @return [void]
      def initialize(jetstream:, endpoints:, logger:, process_message:, **dependencies)
        @jetstream = jetstream
        @endpoints = endpoints
        @logger = logger
        @process_message = process_message
        @callbacks = build_callbacks(dependencies)
        @heartbeat_class = dependencies.fetch(:heartbeat_class, NatsJetstreamHeartbeat)
        @thread_factory = dependencies.fetch(:thread_factory, Thread)
        @subscriptions = []
        @threads = []
      end

      # Starts one pull-consumer loop per configured endpoint, cleaning up on partial startup failure.
      #
      # @return [void]
      def start
        @running = true
        @endpoints.each { |endpoint| start_endpoint(endpoint) }
      rescue StandardError
        stop
        raise
      end

      # Drains in-flight messages by stopping new fetches, waiting for active consumer threads
      # to finish processing and acknowledging, and then unsubscribing pull subscriptions.
      #
      # @return [void]
      def stop
        @running = false
        [threads, subscriptions].each { |list| list.each { |item| item.respond_to?(:join) ? item.join : item.unsubscribe } && list.clear }
      end

      private

      # Builds the JetStream outcome callback builder with an optional durable KV reply store.
      #
      # @param dependencies [Hash] Optional injected dependencies.
      #
      # @return [NatsJetstreamCallbacks]
      def build_callbacks(dependencies)
        reply_store = dependencies.fetch(:reply_store) do
          @jetstream && NatsJetstreamReplyStore.new(
            jetstream: @jetstream, logger: @logger, extra_response_headers: dependencies.fetch(:extra_response_headers, []),
          )
        end
        dependencies.fetch(:callback_builder, NatsJetstreamCallbacks).new(logger: @logger, reply_store:)
      end

      # Starts a consumer loop for one endpoint using its bound consumer's `ack_wait` and `max_deliver`.
      #
      # @param endpoint [NatsJetstreamEndpoint] The endpoint configuration to consume.
      #
      # @return [void]
      def start_endpoint(endpoint)
        subscription = build_subscription(endpoint)
        subscriptions << subscription
        threads << spawn_consumer_thread(subscription, endpoint)
      rescue StandardError => e
        subscription&.unsubscribe unless subscriptions.include?(subscription)
        @logger.error "JetStream endpoint #{endpoint.name} failed to start: ", e
        raise
      end

      # Spawns the pull loop thread for a bound subscription using its server-side `ack_wait` and `max_deliver`.
      #
      # @param subscription [Object] Active JetStream pull subscription.
      # @param endpoint [NatsJetstreamEndpoint] Endpoint configuration.
      #
      # @return [Thread]
      def spawn_consumer_thread(subscription, endpoint)
        bound = bound_consumer_config(subscription)
        interval = @heartbeat_class.interval_for(endpoint, ack_wait: bound&.ack_wait)
        @thread_factory.new { consume_endpoint(subscription, endpoint, interval, bound&.max_deliver) }
      end

      # Creates a durable pull subscription (isolated here for future non-durable consumer modes).
      #
      # @param endpoint [NatsJetstreamEndpoint] The endpoint configuration to subscribe to.
      #
      # @return [Object] The JetStream pull subscription.
      def build_subscription(endpoint)
        durable = NatsJetstreamEndpoint.resolve_durable_name(name: endpoint.name, subject: endpoint.subject, durable: endpoint.durable)
        subject = (endpoint.subject || endpoint.name).to_s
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
        begin
          @jetstream.consumer_info(stream, durable)
        rescue NATS::JetStream::Error::NotFound
          @jetstream.add_consumer(stream, config)
        end
        @jetstream.pull_subscribe(subject, durable, stream:)
      end

      # Reads the bound consumer's configuration from JetStream when available.
      #
      # @param subscription [Object] Active JetStream pull subscription.
      #
      # @return [Object, nil] Bound consumer config struct, or `nil` if unavailable.
      def bound_consumer_config(subscription)
        return nil unless subscription.respond_to?(:jsi) && subscription.jsi && @jetstream.respond_to?(:consumer_info)

        @jetstream.consumer_info(subscription.jsi.stream, subscription.jsi.consumer)&.config
      end

      # Builds the JetStream consumer configuration for an endpoint.
      #
      # @param endpoint [NatsJetstreamEndpoint] The endpoint configuration to translate.
      #
      # @return [Hash] Consumer configuration accepted by `add_consumer` and `pull_subscribe`.
      def consumer_config(endpoint)
        durable_name = NatsJetstreamEndpoint.resolve_durable_name(name: endpoint.name, subject: endpoint.subject, durable: endpoint.durable)
        opts = (endpoint.consumer.respond_to?(:to_h) ? endpoint.consumer.to_h : (endpoint.consumer || {}))
          .reject { |key, _| PROTECTED_CONSUMER_KEYS.include?(key.to_sym) }
        { durable_name:, filter_subject: (endpoint.subject || endpoint.name).to_s, ack_policy: 'explicit' }.merge(opts)
      end

      # Repeatedly fetches and processes batches for one endpoint while the consumer is running.
      #
      # @param subscription [Object] Pull subscription for the endpoint.
      # @param endpoint [NatsJetstreamEndpoint] The endpoint configuration being consumed.
      # @param interval [Float, nil] Heartbeat interval in seconds derived from the bound consumer.
      # @param max_deliver [Integer, nil] Bound consumer `max_deliver` limit.
      #
      # @return [void]
      def consume_endpoint(subscription, endpoint, interval, max_deliver = nil)
        while @running
          begin
            consume_batch(subscription, endpoint, interval, max_deliver)
          rescue NATS::Timeout
            next if @running
          rescue StandardError => e
            @logger.error "JetStream endpoint #{endpoint.name} loop error: ", e
            break unless @running
          end
        end
      end

      # Fetches one batch and starts lease heartbeats for every fetched message immediately.
      #
      # @param subscription [Object] Pull subscription for the endpoint.
      # @param endpoint [NatsJetstreamEndpoint] The endpoint configuration being consumed.
      # @param interval [Float, nil] Heartbeat interval in seconds.
      # @param max_deliver [Integer, nil] Bound consumer `max_deliver` limit.
      #
      # @return [void]
      def consume_batch(subscription, endpoint, interval, max_deliver = nil)
        messages = subscription.fetch(endpoint.batch, timeout: endpoint.fetch_timeout)
        hb_opts = { interval:, logger: @logger, thread_factory: @thread_factory }
        guards = messages.map { |raw_msg| @heartbeat_class.new(raw_msg:, **hb_opts).tap(&:start) }
        messages.zip(guards).each { |raw_msg, guard| dispatch_message(raw_msg, endpoint, guard, max_deliver) }
      ensure
        guards&.each(&:stop)
      end

      # Dispatches one message under its active heartbeat guard and stops the guard once settled.
      #
      # @param raw_msg [Object] Raw JetStream message.
      # @param endpoint [NatsJetstreamEndpoint] The endpoint configuration being consumed.
      # @param guard [NatsJetstreamHeartbeat] Active heartbeat guard for this message.
      # @param max_deliver [Integer, nil] Bound consumer `max_deliver` limit.
      #
      # @return [Object] Result returned by `@process_message`.
      def dispatch_message(raw_msg, endpoint, guard, max_deliver)
        callbacks = @callbacks.callbacks_for(endpoint, heartbeat: guard, max_deliver:)
        @process_message.call(raw_msg, endpoint.handler, callbacks)
      ensure
        guard.stop
      end
    end
  end
end
