# frozen_string_literal: true

require_relative '../nats_request_reply_callbacks'

module Rubyists
  module Leopard
    module Transports
      # Transport adapter backed by the NATS Service API (`$SRV.*` discovery, groups, and request/reply).
      class ServiceApi
        # @!attribute [r] service
        #
        #   @return [Object, nil] The active NATS Service API instance, when started.
        attr_reader :service

        # Builds a NATS Service API transport adapter for one Leopard worker.
        #
        # @param client [Object] Connected NATS client.
        # @param endpoints [Array<Object>] Endpoint definitions routed to this transport.
        # @param groups [Hash{Symbol,String => Hash}] Group definitions declared on the service class.
        # @param service_opts [Hash] Options forwarded to `client.services.add`.
        # @param service_name [String] Default service name derived from the worker class.
        # @param process_message [#call] Callable that executes Leopard's middleware and handler pipeline.
        # @param callbacks [NatsRequestReplyCallbacks] Request/reply outcome callback helper.
        #
        # @return [void]
        def initialize(client:, endpoints:, groups:, service_opts:, service_name:, process_message:, callbacks:) # rubocop:disable Metrics/ParameterLists
          @client = client
          @endpoints = endpoints
          @groups = groups
          @service_opts = service_opts
          @service_name = service_name
          @process_message = process_message
          @callbacks = callbacks
          @service = nil
        end

        # Registers the NATS service, groups, and request/reply endpoints when endpoints are present.
        #
        # @return [Object, nil] The created NATS service, or `nil` when no endpoints are bound.
        def start
          return if @endpoints.empty?

          @service = @client.services.add(build_service_opts)
          add_endpoints(@endpoints, add_groups(@groups))
          @service
        end

        # Stops the active NATS service if one was started.
        #
        # @return [void]
        def stop
          @service&.stop
        end

        # Returns Prometheus saturation metric rows for endpoints bound to this transport.
        #
        # @param worker_index [Integer] Position of the owning worker in the workers array.
        #
        # @return [Array<Hash>] Metric rows for each active Service API endpoint.
        def subject_metrics(worker_index)
          return [] unless @service

          @service.endpoints.filter_map { |endpoint| endpoint_subject_metrics(endpoint, worker_index) }
        end

        private

        # Builds the NATS service registration options with Leopard defaults applied.
        #
        # @return [Hash] Complete service options including default name and version.
        def build_service_opts
          {
            name: @service_name,
            version: '0.1.0',
          }.merge(@service_opts || {})
        end

        # Registers all declared groups on the NATS service.
        #
        # @param defs [Hash{Symbol,String => Hash}] Group definitions keyed by name.
        #
        # @return [Hash{Symbol,String => Object}] Created NATS group objects keyed by name.
        def add_groups(defs)
          created = {}
          defs.each_key { |name| build_group(defs, created, name) }
          created
        end

        # Recursively registers a group and its parent chain on the NATS service.
        #
        # @param defs [Hash{Symbol,String => Hash}] Group definitions keyed by name.
        # @param cache [Hash{Symbol,String => Object}] Memoized created groups.
        # @param name [Symbol, String] Group name to register.
        #
        # @return [Object] The created NATS group.
        # @raise [ArgumentError] If the requested group was never defined.
        def build_group(defs, cache, name)
          return cache[name] if cache.key?(name)

          gdef = defs[name]
          raise ArgumentError, "Group #{name} not defined" unless gdef

          parent = gdef[:parent] ? build_group(defs, cache, gdef[:parent]) : @service
          cache[name] = parent.groups.add(gdef[:name], queue: gdef[:queue])
        end

        # Registers all request/reply endpoints on their target group or root service.
        #
        # @param endpoints [Array<Object>] Endpoint definitions to bind.
        # @param group_map [Hash{Symbol,String => Object}] Created NATS groups keyed by name.
        #
        # @return [void]
        # @raise [ArgumentError] If an endpoint references an undefined group.
        def add_endpoints(endpoints, group_map)
          endpoints.each do |ep|
            grp = ep.group
            parent = grp ? group_map[grp] : @service
            raise ArgumentError, "Group #{grp} not defined" if grp && parent.nil?

            build_endpoint(parent, ep)
          end
        end

        # Registers a single endpoint on a NATS service or group.
        #
        # @param parent [Object] Parent NATS service or group.
        # @param ept [Object] Endpoint definition.
        #
        # @return [void]
        def build_endpoint(parent, ept)
          parent.endpoints.add(ept.name, subject: ept.subject, queue: ept.queue) do |raw_msg|
            @process_message.call(raw_msg, ept.handler, @callbacks.callbacks)
          end
        end

        # Extracts per-subject saturation metrics for a single Service API endpoint.
        #
        # @param endpoint [Object] A NATS service endpoint.
        # @param worker_index [Integer] Position of the owning worker.
        #
        # @return [Hash, nil] Metric row, or `nil` when the endpoint handler is not yet active.
        def endpoint_subject_metrics(endpoint, worker_index)
          # TODO: use endpoint.handler once nats-pure.rb adds attr_reader :handler to NATS::Service::Endpoint
          sub = endpoint.instance_variable_get(:@handler)
          return unless sub

          concurrency = sub.instance_variable_get(:@processing_concurrency).to_i
          {
            worker: worker_index,
            subject: endpoint.subject.to_s,
            busy_slots: concurrency - sub.concurrency_semaphore.available_permits,
            capacity_slots: concurrency,
            pending: sub.pending_queue&.size.to_i,
          }
        end
      end
    end
  end
end
