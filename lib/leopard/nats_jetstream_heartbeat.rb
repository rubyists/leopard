# frozen_string_literal: true

module Rubyists
  module Leopard
    # Maintains an automatic `in_progress` lease heartbeat for a JetStream message
    # and serializes progress ticks against terminal acknowledgments (`ack_sync`, `nak`, `term`).
    class NatsJetstreamHeartbeat
      # Default JetStream consumer `ack_wait` in seconds when not explicitly configured.
      DEFAULT_ACK_WAIT = 30

      # Resolves the heartbeat interval in seconds for an endpoint, or `nil` when disabled.
      #
      # @param endpoint [NatsJetstreamEndpoint] Endpoint configuration to inspect.
      #
      # @return [Float, nil] Interval in seconds between `in_progress` signals, or `nil` if disabled.
      # @raise [ConfigurationError] If `in_progress_interval` is neither `nil`, `false`, nor a positive number.
      def self.interval_for(endpoint)
        configured = endpoint.in_progress_interval
        return nil if configured == false
        return validate_interval!(configured) unless configured.nil?

        ack_wait_for(endpoint) / 2.0
      end

      # Extracts the configured `ack_wait` in seconds for an endpoint, falling back to {DEFAULT_ACK_WAIT}.
      #
      # @param endpoint [NatsJetstreamEndpoint] Endpoint configuration to inspect.
      #
      # @return [Numeric] Effective `ack_wait` duration in seconds.
      def self.ack_wait_for(endpoint)
        opts = endpoint.consumer.respond_to?(:to_h) ? endpoint.consumer.to_h : (endpoint.consumer || {})
        ack_wait = opts[:ack_wait] || opts['ack_wait'] || DEFAULT_ACK_WAIT
        ack_wait.positive? ? ack_wait : DEFAULT_ACK_WAIT
      end

      # Validates an explicit heartbeat interval value.
      #
      # @param value [Object] Candidate interval value.
      #
      # @return [Float] Validated positive interval in seconds.
      # @raise [ConfigurationError] If the interval is not a positive number.
      def self.validate_interval!(value)
        return value.to_f if value.is_a?(Numeric) && value.positive?

        raise ConfigurationError, "Invalid in_progress_interval: #{value.inspect}. Expected a positive number or false."
      end

      # Builds a heartbeat controller for a single in-flight JetStream message.
      #
      # @param raw_msg [Object] Raw JetStream message supporting `#in_progress`.
      # @param interval [Numeric, nil] Seconds between `in_progress` ticks, or `nil` to disable background ticking.
      # @param logger [#warn] Logger used if an `in_progress` tick fails.
      # @param thread_factory [Class] Thread-like factory used to spawn the heartbeat loop.
      #
      # @return [void]
      def initialize(raw_msg:, interval:, logger:, thread_factory: Thread)
        @raw_msg = raw_msg
        @interval = interval
        @logger = logger
        @thread_factory = thread_factory
        @mutex = Mutex.new
        @cv = ConditionVariable.new
        @settled = false
        @stopped = false
        @thread = nil
      end

      # Runs a block with the heartbeat active and guarantees cleanup on exit.
      #
      # @yield [self] Executes message processing while the heartbeat keeps the lease alive.
      #
      # @return [Object] The return value of the yielded block.
      def run
        start
        yield self
      ensure
        stop
      end

      # Starts the background `in_progress` thread when enabled and supported by the raw message.
      #
      # @return [Thread, nil] The spawned heartbeat thread, or `nil` when disabled.
      def start
        return unless @interval&.positive? && @raw_msg.respond_to?(:in_progress)

        @thread = @thread_factory.new { heartbeat_loop }
      end

      # Marks the message as terminally settled so no further `in_progress` ticks are sent,
      # then executes the terminal acknowledgment block.
      #
      # @yield Executes the terminal acknowledgment (`ack_sync`, `ack`, `nak`, or `term`).
      #
      # @return [Object] The return value of the yielded block.
      def settle
        @mutex.synchronize do
          @settled = true
          @cv.broadcast
        end
        yield
      end

      # Stops the background heartbeat thread immediately and waits for it to exit.
      #
      # @return [void]
      def stop
        @mutex.synchronize do
          @stopped = true
          @cv.broadcast
        end
        @thread&.join
      end

      private

      # Periodically sends `in_progress` until settled or stopped.
      #
      # @return [void]
      def heartbeat_loop
        @mutex.synchronize do
          until @stopped || @settled
            @cv.wait(@mutex, @interval)
            break if @stopped || @settled

            send_in_progress
          end
        end
      end

      # Sends a single `in_progress` signal to JetStream, logging transient errors without crashing.
      #
      # @return [void]
      def send_in_progress
        @raw_msg.in_progress
      rescue StandardError => e
        @logger.warn 'Failed to send JetStream in_progress heartbeat: ', e
      end
    end
  end
end
