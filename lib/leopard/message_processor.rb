# frozen_string_literal: true

module Rubyists
  module Leopard
    # Composes middleware around Leopard handlers and routes their results to transport callbacks.
    class MessageProcessor
      private attr_reader :execute_handler, :logger, :middleware, :wrapper_factory

      # Builds a reusable processor for request/reply and JetStream transports.
      #
      # @param wrapper_factory [#call] Callable that wraps a raw transport message in a {MessageWrapper}-compatible object.
      # @param middleware [#call] Callable returning the current middleware stack.
      # @param execute_handler [#call] Callable that executes the endpoint handler with the wrapped message.
      # @param logger [#error] Logger used for processing failures.
      #
      # @return [void]
      def initialize(wrapper_factory:, middleware:, execute_handler:, logger:)
        @wrapper_factory = wrapper_factory
        @middleware = middleware
        @execute_handler = execute_handler
        @logger = logger
      end

      # Processes a raw message through middleware and handler, then dispatches the terminal callback.
      #
      # Running callbacks after middleware unwinds lets idempotency middleware mark completion before `ack_sync`.
      #
      # @param raw_msg [Object] The raw transport message from NATS.
      # @param handler [Proc] The endpoint handler to execute.
      # @param callbacks [Hash{Symbol => #call}] Success, failure, and error callbacks for the transport.
      #
      # @return [Object] The handler or middleware result monad.
      def process(raw_msg, handler, callbacks)
        wrapper = wrapper_factory.call(raw_msg)
        result, callback = execute_stack(wrapper, handler, callbacks)
        return result unless callback

        callback.call(wrapper, result)
        result
      end

      private

      # Executes the middleware stack and selects the terminal callback without catching callback errors.
      #
      # @param wrapper [MessageWrapper] The wrapped transport message.
      # @param handler [Proc] The endpoint handler to execute.
      # @param callbacks [Hash{Symbol => #call}] Transport callbacks keyed by outcome.
      #
      # @return [Array(Dry::Monads::Result, #call, nil)] The result monad and terminal callback, or `nil` on error.
      def execute_stack(wrapper, handler, callbacks)
        handler_error = nil
        result = app(handler, ->(err) { handler_error = err }).call(wrapper)
        if handler_error && result.is_a?(Dry::Monads::Failure) && result.failure.equal?(handler_error)
          return [result, ->(msg, _res) { callbacks[:on_error].call(msg, handler_error) }]
        end

        [result, resolve_callback(result, callbacks)]
      rescue StandardError => e
        logger.error 'Error processing message: ', e
        callbacks[:on_error].call(wrapper, e)
        [Dry::Monads::Result::Failure.new(e), nil]
      end

      # Builds the middleware stack around the terminal handler runner.
      #
      # @param handler [Proc] The endpoint handler to execute at the core of the stack.
      # @param on_handler_error [#call] Recorder called when the handler raises a `StandardError`.
      #
      # @return [#call] The composed middleware application.
      def app(handler, on_handler_error)
        middleware.call.reverse_each.reduce(base_app(handler, on_handler_error)) do |current, entry|
          instantiate_middleware(current, entry)
        end
      end

      # Instantiates one middleware entry, supporting both 3-tuple and 4-tuple (`**kwargs`) registrations.
      #
      # @param current [#call] Downstream middleware/handler callable.
      # @param entry [Array] Middleware tuple `[klass, args, blk]` or `[klass, args, kwargs, blk]`.
      #
      # @return [#call]
      def instantiate_middleware(current, entry)
        if entry.length == 4
          klass, args, kwargs, blk = entry
          kwargs.empty? ? klass.new(current, *args, &blk) : klass.new(current, *args, **kwargs, &blk)
        else
          klass, args, blk = entry
          klass.new(current, *args, &blk)
        end
      end

      # Runs the handler and surfaces raised errors to outer middleware as a `Failure`.
      #
      # @param handler [Proc] The endpoint handler to execute.
      # @param on_handler_error [#call] Recorder called when the handler raises a `StandardError`.
      #
      # @return [Proc] The terminal application for the middleware chain.
      def base_app(handler, on_handler_error)
        lambda do |wrapper|
          execute_handler.call(wrapper, handler)
        rescue StandardError => e
          logger.error 'Error processing message: ', e
          on_handler_error.call(e)
          Dry::Monads::Result::Failure.new(e)
        end
      end

      # Selects the transport callback matching a {Dry::Monads::Result}.
      #
      # @param result [Dry::Monads::Result] The handler result to route.
      # @param callbacks [Hash{Symbol => #call}] Transport callbacks keyed by outcome.
      #
      # @return [#call] The transport callback for the routed result.
      # @raise [ResultError] If the handler returned a non-result object.
      def resolve_callback(result, callbacks)
        case result
        in Dry::Monads::Success
          callbacks[:on_success]
        in Dry::Monads::Failure
          callbacks[:on_failure]
        else
          logger.error('Unexpected result: ', result:)
          raise ResultError, "Unexpected Response from Handler, must respond with a Success or Failure monad: #{result}"
        end
      end
    end
  end
end
