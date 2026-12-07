# frozen_string_literal: true

module Rubyists
  module Leopard
    # Maintains an automatic `in_progress` lease heartbeat for a JetStream message
    # and serializes progress ticks against terminal acknowledgments (`ack_sync`, `nak`, `term`).
    class NatsJetstreamHeartbeat
      # Default JetStream consumer `ack_wait` in seconds when not explicitly configured.
      DEFAULT_ACK_WAIT = 30

      # Resolves the heartbeat interval in seconds for an endpoint, preferring the bound consumer's `ack_wait`.
      #
      # @param endpoint [NatsJetstreamEndpoint] Endpoint configuration to inspect.
      # @param ack_wait [Numeric, nil] Actual `ack_wait` in seconds from the bound JetStream consumer, when available.
      #
      # @return [Float, nil] Interval in seconds between `in_progress` signals, or `nil` if disabled.
      # @raise [ConfigurationError] If `in_progress_interval` is invalid or `>= ack_wait`.
      def self.interval_for(endpoint, ack_wait: nil)
        configured = endpoint.in_progress_interval
        return nil if configured == false

        effective_ack_wait = positive_number(ack_wait) || ack_wait_for(endpoint)
        return validate_explicit_interval!(configured, effective_ack_wait, endpoint.name) unless configured.nil?

        effective_ack_wait / 2.0
      end

      # Extracts the configured `ack_wait` in seconds for an endpoint, falling back to {DEFAULT_ACK_WAIT}.
      #
      # @param endpoint [NatsJetstreamEndpoint] Endpoint configuration to inspect.
      #
      # @return [Numeric] Effective `ack_wait` duration in seconds.
      def self.ack_wait_for(endpoint)
        opts = endpoint.consumer.respond_to?(:to_h) ? endpoint.consumer.to_h : (endpoint.consumer || {})
        positive_number(opts[:ack_wait] || opts['ack_wait']) || DEFAULT_ACK_WAIT
      end

      # Validates an explicit heartbeat interval and ensures it is strictly less than `ack_wait`.
      #
      # @param value [Object] Candidate interval value.
      # @param ack_wait [Numeric] Effective `ack_wait` in seconds.
      # @param endpoint_name [Symbol, String] Endpoint name for error reporting.
      #
      # @return [Float] Validated positive interval in seconds.
      # @raise [ConfigurationError] If the interval is non-positive or not shorter than `ack_wait`.
      def self.validate_explicit_interval!(value, ack_wait, endpoint_name)
        interval = positive_number(value)
        raise ConfigurationError, "Invalid in_progress_interval: #{value.inspect}. Expected a positive number or false." unless interval
        return interval if interval < ack_wait

        raise ConfigurationError,
          "in_progress_interval (#{interval}s) must be less than ack_wait (#{ack_wait}s) for endpoint #{endpoint_name}"
      end

      # Returns `value.to_f` when `value` is a positive `Numeric`, otherwise `nil`.
      #
      # @param value [Object] Candidate numeric duration.
      #
      # @return [Float, nil]
      def self.positive_number(value)
        value.is_a?(Numeric) && value.positive? ? value.to_f : nil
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
