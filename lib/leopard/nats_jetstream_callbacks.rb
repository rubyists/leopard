# frozen_string_literal: true

require_relative 'errors'

module Rubyists
  module Leopard
    # Maps Leopard handler outcomes to JetStream `ack_sync`/`ack`, `nak`, and `term` operations.
    class NatsJetstreamCallbacks
      # Default timeout in seconds for synchronous double-acknowledgments (`ack_sync`).
      DEFAULT_ACK_SYNC_TIMEOUT = 5

      # Supported acknowledgment modes for successful JetStream deliveries.
      ACK_MODES = %i[sync async].freeze

      # Builds a callback set for JetStream message outcomes.
      #
      # @param logger [#error] Logger used for failures, ack errors, and unhandled exceptions.
      #
      # @return [void]
      def initialize(logger:)
        @logger = logger
      end

      # Returns transport callbacks for a JetStream endpoint.
      #
      # @param endpoint [NatsJetstreamEndpoint] The endpoint configuration being consumed.
      # @param heartbeat [NatsJetstreamHeartbeat, nil] Optional per-message heartbeat guard synchronized on settle.
      #
      # @return [Hash{Symbol => #call}] Outcome callbacks keyed by `:on_success`, `:on_failure`, and `:on_error`.
      def callbacks_for(endpoint, heartbeat: nil)
        {
          on_success: ->(wrapper, _result) { settle(heartbeat) { ack_message(wrapper, endpoint) } },
          on_failure: ->(wrapper, result) { settle(heartbeat) { nak_message(wrapper, result, endpoint) } },
          on_error: ->(wrapper, error) { settle(heartbeat) { term_message(wrapper, error) } },
        }
      end

      private

      # Executes a terminal acknowledgment callback, coordinating with any active heartbeat guard.
      #
      # @param heartbeat [NatsJetstreamHeartbeat, nil] Active heartbeat guard, if present.
      # @yield Executes the terminal JetStream acknowledgment operation.
      #
      # @return [Object] Return value of the yielded block.
      def settle(heartbeat, &)
        return yield unless heartbeat

        heartbeat.settle(&)
      end

      # Acknowledges a successfully processed JetStream message using `ack_sync` by default.
      #
      # @param wrapper [MessageWrapper] Wrapped JetStream message.
      # @param endpoint [NatsJetstreamEndpoint] Endpoint configuration controlling ack mode and timeout.
      #
      # @return [Object] Result of the JetStream ack call.
      # @raise [ConfigurationError] If the endpoint's `ack_mode` is not supported.
      def ack_message(wrapper, endpoint)
        case resolve_ack_mode(endpoint)
        when :sync
          ack_sync_message(wrapper, endpoint)
        when :async
          wrapper.raw.ack
        end
      end

      # Performs a synchronous double-acknowledgment (`ack_sync`) and logs any failure before re-raising.
      #
      # @param wrapper [MessageWrapper] Wrapped JetStream message.
      # @param endpoint [NatsJetstreamEndpoint] Endpoint configuration supplying `ack_sync_timeout`.
      #
      # @return [Object] The server's ack confirmation response.
      # @raise [StandardError] Re-raises any transport error raised by `ack_sync`.
      def ack_sync_message(wrapper, endpoint)
        timeout = endpoint.ack_sync_timeout || DEFAULT_ACK_SYNC_TIMEOUT
        wrapper.raw.ack_sync(timeout:)
      rescue StandardError => e
        @logger.error 'Failed to synchronously acknowledge JetStream message: ', e
        raise
      end

      # Resolves and validates the acknowledgment mode for an endpoint.
      #
      # @param endpoint [NatsJetstreamEndpoint] Endpoint configuration to inspect.
      #
      # @return [Symbol] `:sync` or `:async`.
      # @raise [ConfigurationError] If `ack_mode` is unsupported.
      def resolve_ack_mode(endpoint)
        mode = (endpoint.ack_mode || :sync).to_sym
        return mode if ACK_MODES.include?(mode)

        raise ConfigurationError, "Invalid ack_mode: #{endpoint.ack_mode.inspect}. Supported modes: #{ACK_MODES.join(', ')}"
      rescue NoMethodError
        raise ConfigurationError, "Invalid ack_mode: #{endpoint.ack_mode.inspect}. Supported modes: #{ACK_MODES.join(', ')}"
      end

      # Negatively acknowledges a failed JetStream message, optionally delaying redelivery.
      #
      # @param wrapper [MessageWrapper] Wrapped JetStream message.
      # @param result [Dry::Monads::Failure] Failed handler result.
      # @param endpoint [NatsJetstreamEndpoint] Endpoint configuration for the message.
      #
      # @return [void]
      def nak_message(wrapper, result, endpoint)
        log_failure(result.failure)
        return wrapper.raw.nak unless endpoint.nak_delay

        wrapper.raw.nak(delay: endpoint.nak_delay)
      end

      # Terminates a JetStream message after an unhandled exception.
      #
      # @param wrapper [MessageWrapper] Wrapped JetStream message.
      # @param error [StandardError] The unhandled exception.
      #
      # @return [void]
      def term_message(wrapper, error)
        @logger.error 'Unhandled JetStream error: ', error
        wrapper.raw.term
      end

      # Logs the failure payload returned by a handler.
      #
      # @param failure [Object] The failure payload from the handler.
      #
      # @return [void]
      def log_failure(failure)
        @logger.error 'Error processing message: ', failure
      end
    end
  end
end
