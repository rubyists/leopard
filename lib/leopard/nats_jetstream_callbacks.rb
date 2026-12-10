# frozen_string_literal: true

require_relative 'errors'

module Rubyists
  module Leopard
    # Maps Leopard handler outcomes to JetStream durable KV replies and `ack_sync`/`ack`, `nak`, and `term`.
    class NatsJetstreamCallbacks
      # Default timeout in seconds for synchronous double-acknowledgments (`ack_sync`).
      DEFAULT_ACK_SYNC_TIMEOUT = 5

      # Supported acknowledgment modes for successful JetStream deliveries.
      ACK_MODES = %i[sync async].freeze

      # Builds a callback set for JetStream message outcomes.
      #
      # @param logger [#error] Logger used for failures, ack errors, and unhandled exceptions.
      # @param reply_store [NatsJetstreamReplyStore, nil] Optional store for durable KV replies.
      #
      # @return [void]
      def initialize(logger:, reply_store: nil)
        @logger = logger
        @reply_store = reply_store
      end

      # Returns transport callbacks for a JetStream endpoint.
      #
      # @param endpoint [NatsJetstreamEndpoint] The endpoint configuration being consumed.
      # @param heartbeat [NatsJetstreamHeartbeat, nil] Optional per-message heartbeat guard synchronized on settle.
      # @param max_deliver [Integer, nil] Bound consumer's `max_deliver` limit, used to detect terminal `nak`s.
      #
      # @return [Hash{Symbol => #call}] Outcome callbacks keyed by `:on_success`, `:on_failure`, and `:on_error`.
      def callbacks_for(endpoint, heartbeat: nil, max_deliver: nil)
        {
          on_success: ->(wrapper, result) { settle(heartbeat) { handle_success(wrapper, result, endpoint) } },
          on_failure: ->(wrapper, result) { settle(heartbeat) { handle_failure(wrapper, result, endpoint, max_deliver) } },
          on_error: ->(wrapper, error) { settle(heartbeat) { handle_error(wrapper, error, endpoint) } },
        }
      end

      private

      # Executes a terminal acknowledgment callback, coordinating with any active heartbeat guard.
      #
      # @param heartbeat [NatsJetstreamHeartbeat, nil] Active heartbeat guard, if present.
      # @yield Executes the terminal JetStream settlement operation.
      #
      # @return [Object] Return value of the yielded block.
      def settle(heartbeat, &)
        return yield unless heartbeat

        heartbeat.settle(&)
      end

      # Persists any requested durable KV reply strictly before acknowledging the message.
      #
      # @param wrapper [MessageWrapper] Wrapped JetStream message.
      # @param result [Dry::Monads::Success] Successful handler result.
      # @param endpoint [NatsJetstreamEndpoint] Endpoint configuration.
      #
      # @return [Object] Result of the JetStream ack call.
      def handle_success(wrapper, result, endpoint)
        if reply_enabled?(wrapper)
          @reply_store.write_success(wrapper, result.value!, bucket: endpoint.reply_bucket, ttl: endpoint.reply_ttl)
        end
        ack_message(wrapper, endpoint)
      end

      # Handles a failed result: terminal failures write any durable reply immediately and call `term`;
      # retryable failures write a durable reply only when retries are exhausted, then call `nak`.
      #
      # @param wrapper [MessageWrapper] Wrapped JetStream message.
      # @param result [Dry::Monads::Failure] Failed handler result.
      # @param endpoint [NatsJetstreamEndpoint] Endpoint configuration.
      # @param max_deliver [Integer, nil] Bound consumer `max_deliver` limit.
      #
      # @return [void]
      def handle_failure(wrapper, result, endpoint, max_deliver)
        terminal = terminal_failure?(result.failure)
        reply_ok = write_best_effort_reply(wrapper) do
          next if result.failure == :in_progress || (!terminal && !final_delivery?(wrapper, max_deliver))

          @reply_store.write_failure(wrapper, result.failure, bucket: endpoint.reply_bucket, ttl: endpoint.reply_ttl)
        end
        terminal && reply_ok ? reject_message(wrapper, result.failure) : nak_message(wrapper, result, endpoint)
      end

      # Reports whether a failure payload explicitly marks a permanent, non-retryable rejection.
      #
      # Requires the boolean `true` (`terminal: true` or `'terminal' => true`); non-boolean values
      # such as `'true'` are treated as retryable.
      #
      # @param failure [Object] Unwrapped failure payload.
      #
      # @return [Boolean]
      def terminal_failure?(failure)
        failure.is_a?(Hash) && (failure[:terminal] == true || failure['terminal'] == true)
      end

      # Writes a durable error reply (best-effort) before terminating the message.
      #
      # @param wrapper [MessageWrapper] Wrapped JetStream message.
      # @param error [StandardError] Unhandled exception.
      # @param endpoint [NatsJetstreamEndpoint] Endpoint configuration.
      #
      # @return [void]
      def handle_error(wrapper, error, endpoint)
        write_best_effort_reply(wrapper) do
          @reply_store.write_error(wrapper, code: '500', description: error.message, bucket: endpoint.reply_bucket, ttl: endpoint.reply_ttl)
        end
        term_message(wrapper, error)
      end

      # Executes a terminal error-reply write without raising if KV is unavailable.
      #
      # @param wrapper [MessageWrapper] Wrapped JetStream message.
      # @yield Performs the KV reply write.
      #
      # @return [Boolean] `true` when skipped or written cleanly, `false` if KV persistence raised.
      def write_best_effort_reply(wrapper)
        return true unless reply_enabled?(wrapper)

        yield
        true
      rescue StandardError => e
        @logger.error 'Failed to write durable JetStream error reply: ', e
        false
      end

      # Reports whether durable reply persistence is configured and supported for `wrapper`.
      #
      # @param wrapper [Object] Wrapped message.
      #
      # @return [Boolean]
      def reply_enabled?(wrapper)
        !@reply_store.nil? && wrapper.respond_to?(:reply_key)
      end

      # Reports whether `wrapper` is on its final JetStream delivery attempt according to `max_deliver`.
      #
      # @param wrapper [MessageWrapper] Wrapped JetStream message.
      # @param max_deliver [Integer, nil] Consumer `max_deliver` setting.
      #
      # @return [Boolean]
      def final_delivery?(wrapper, max_deliver)
        return false unless max_deliver.is_a?(Integer) && max_deliver.positive?

        delivered = wrapper.respond_to?(:metadata) ? wrapper.metadata&.num_delivered.to_i : 0
        delivered >= max_deliver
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
        when :sync then ack_sync_message(wrapper, endpoint)
        when :async then wrapper.raw.ack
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
        raw = endpoint.ack_mode.nil? ? :sync : endpoint.ack_mode
        mode = raw.respond_to?(:to_sym) ? raw.to_sym : nil
        return mode if ACK_MODES.include?(mode)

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
        @logger.error 'Error processing message: ', result.failure
        endpoint.nak_delay ? wrapper.raw.nak(delay: endpoint.nak_delay) : wrapper.raw.nak
      end

      # Terminates a JetStream message after a permanent rejection (such as a `terminal: true` codec failure).
      #
      # @param wrapper [MessageWrapper] Wrapped JetStream message.
      # @param failure [Object] Unwrapped terminal failure payload.
      #
      # @return [void]
      def reject_message(wrapper, failure)
        log_method = @logger.respond_to?(:warn) ? :warn : :error
        @logger.public_send(log_method, 'Terminating permanently rejected JetStream message: ', failure)
        wrapper.raw.term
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
    end
  end
end
