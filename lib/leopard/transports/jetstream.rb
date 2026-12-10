# frozen_string_literal: true

require_relative '../errors'
require_relative '../nats_jetstream_consumer'
require_relative '../nats_jetstream_endpoint'

module Rubyists
  module Leopard
    module Transports
      # Transport adapter backed by durable NATS JetStream pull consumers.
      class JetStream
        # Default JetStream endpoint options enforcing strict exactly-once consumer semantics.
        DEFAULT_ENDPOINT_OPTIONS = {
          stream: nil,
          durable: nil,
          consumer: nil,
          batch: 1,
          fetch_timeout: 5,
          nak_delay: nil,
          ack_mode: :sync,
          ack_sync_timeout: 5,
          in_progress_interval: nil,
          reply_bucket: nil,
          reply_ttl: nil,
        }.freeze

        # @!attribute [r] consumer
        #
        #   @return [NatsJetstreamConsumer, nil] The active JetStream pull-consumer coordinator, when started.
        # @!attribute [r] jetstream_endpoints
        #
        #   @return [Array<NatsJetstreamEndpoint>] Normalized JetStream endpoint definitions for this transport.
        attr_reader :consumer, :jetstream_endpoints

        # Translates a unified endpoint definition into a {NatsJetstreamEndpoint}.
        #
        # @param endpoint [Object] Unified Leopard endpoint definition.
        # @param groups [Hash{Symbol,String => Hash}] Group definitions declared on the service class.
        # @param default_options [Hash] Top-level transport defaults declared via `transport :jetstream, ...`.
        #
        # @return [NatsJetstreamEndpoint] Normalized JetStream endpoint definition.
        # @raise [ArgumentError] If the endpoint references an undefined group.
        # @raise [ConfigurationError] If `durable: false` or an invalid durable name is configured.
        def self.build_endpoint(endpoint, groups: {}, default_options: {})
          opts = merge_options(default_options, endpoint.transport_opts || {})
          subject = resolve_subject(endpoint, groups)
          durable = NatsJetstreamEndpoint.resolve_durable_name(name: endpoint.name, subject:, durable: opts[:durable])
          attrs = DEFAULT_ENDPOINT_OPTIONS.merge(opts, name: endpoint.name, subject:, durable:, handler: endpoint.handler)
          NatsJetstreamEndpoint.new(**attrs)
        end

        # Merges top-level transport defaults with per-endpoint options, combining nested `consumer:` hashes.
        #
        # @param defaults [Hash] Top-level transport options.
        # @param overrides [Hash] Per-endpoint transport options.
        #
        # @return [Hash] Merged transport options.
        def self.merge_options(defaults, overrides)
          merged = (defaults || {}).merge(overrides || {})
          default_consumer = consumer_hash((defaults || {})[:consumer])
          override_consumer = consumer_hash((overrides || {})[:consumer])
          merged[:consumer] = default_consumer.merge(override_consumer) unless default_consumer.empty? && override_consumer.empty?
          merged
        end

        # Resolves the full dot-separated JetStream subject, including any nested group prefixes.
        #
        # @param endpoint [Object] Endpoint definition.
        # @param groups [Hash{Symbol,String => Hash}] Group definitions keyed by name.
        #
        # @return [String] The resolved JetStream subject.
        # @raise [ArgumentError] If a referenced group is undefined.
        def self.resolve_subject(endpoint, groups)
          prefix = group_prefix(endpoint.group, groups)
          leaf = (endpoint.subject || endpoint.name).to_s
          prefix.empty? ? leaf : [*prefix, leaf].join('.')
        end

        # Resolves a group chain into an ordered array of group name strings.
        #
        # @param group_name [Symbol, String, nil] Target group name.
        # @param groups [Hash{Symbol,String => Hash}] Group definitions keyed by name.
        #
        # @return [Array<String>] Ordered parent-to-child group prefixes.
        # @raise [ArgumentError] If any group in the chain is undefined.
        def self.group_prefix(group_name, groups)
          return [] unless group_name

          gdef = groups[group_name]
          raise ArgumentError, "Group #{group_name} not defined" unless gdef

          [*group_prefix(gdef[:parent], groups), gdef[:name].to_s]
        end

        # Normalizes an optional consumer config into a symbol-keyed hash.
        #
        # @param consumer [Hash, #to_h, nil] Consumer config object.
        #
        # @return [Hash{Symbol => Object}] Symbol-keyed consumer options hash.
        def self.consumer_hash(consumer)
          return {} unless consumer

          hash = consumer.respond_to?(:to_h) ? consumer.to_h : consumer
          hash.transform_keys(&:to_sym)
        end

        # Builds a durable JetStream transport adapter for one Leopard worker.
        #
        # @param client [Object] Connected NATS client.
        # @param endpoints [Array<Object>] Unified endpoint definitions routed to this transport.
        # @param groups [Hash{Symbol,String => Hash}] Group definitions declared on the service class.
        # @param process_message [#call] Callable that executes Leopard's middleware and handler pipeline.
        # @param logger [#error] Logger used for consumer and heartbeat errors.
        # @param default_options [Hash] Top-level JetStream transport defaults.
        # @param consumer_class [Class] Consumer coordinator class (defaults to {NatsJetstreamConsumer}).
        # @param thread_factory [Class] Thread factory used for consumer and heartbeat loops.
        # @param extra_response_headers [Array<String>] Optional extra allowlisted response headers from codec `.response_headers`.
        #
        # @return [void]
        def initialize( # rubocop:disable Metrics/ParameterLists
          client:,
          endpoints:,
          groups:,
          process_message:,
          logger:,
          default_options: {},
          consumer_class: NatsJetstreamConsumer,
          thread_factory: Thread,
          extra_response_headers: []
        )
          @client = client
          @process_message = process_message
          @logger = logger
          @consumer_class = consumer_class
          @thread_factory = thread_factory
          @extra_response_headers = Array(extra_response_headers)
          @jetstream_endpoints = endpoints.map { |ep| self.class.build_endpoint(ep, groups:, default_options:) }
          validate_unique_durables!(@jetstream_endpoints)
          @consumer = nil
        end

        # Starts durable JetStream pull-consumer loops when endpoints are present.
        #
        # @return [NatsJetstreamConsumer, nil] The started consumer coordinator, or `nil` when empty.
        def start
          return if @jetstream_endpoints.empty?

          extra = @extra_response_headers.empty? ? {} : { extra_response_headers: @extra_response_headers }
          @consumer = @consumer_class.new(
            jetstream: @client.jetstream, endpoints: @jetstream_endpoints,
            logger: @logger, process_message: @process_message, thread_factory: @thread_factory, **extra
          )
          @consumer.start
          @consumer
        end

        # Drains and stops active JetStream pull-consumer loops.
        #
        # @return [void]
        def stop
          @consumer&.stop
        end

        # Returns Prometheus subject metrics for this transport.
        #
        # @param _worker_index [Integer] Position of the owning worker.
        #
        # @return [Array<Hash>] Empty array (Service API saturation slots do not apply to pull consumers).
        def subject_metrics(_worker_index)
          []
        end

        private

        # Ensures no two JetStream endpoints in the same listener collide on one durable name.
        #
        # @param endpoints [Array<NatsJetstreamEndpoint>] Built JetStream endpoints.
        #
        # @return [void]
        # @raise [ConfigurationError] If two endpoints share the same durable name.
        def validate_unique_durables!(endpoints)
          seen = {}
          endpoints.each do |ep|
            if seen.key?(ep.durable)
              raise ConfigurationError, "Duplicate JetStream durable name #{ep.durable.inspect} for endpoint #{ep.name}"
            end

            seen[ep.durable] = ep.name
          end
        end
      end
    end
  end
end
