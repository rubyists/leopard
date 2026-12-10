# frozen_string_literal: true

require 'json'

module Rubyists
  module Leopard
    # Maps Leopard handler outcomes to request/reply response behavior.
    class NatsRequestReplyCallbacks
      # Builds a callback set for request/reply endpoint outcomes.
      #
      # @param logger [#error] Logger used by the default failure log policy.
      # @param failure_log_policy [#call, nil] Optional policy called with a
      #   failure payload before it is returned to the requester.
      #
      # @return [void]
      def initialize(logger:, failure_log_policy: nil)
        @failure_log_policy = failure_log_policy || lambda do |failure|
          logger.error 'Error processing message: ', failure
        end
      end

      # Returns transport callbacks for request/reply endpoints.
      #
      # @return [Hash{Symbol => #call}] Outcome callbacks keyed by `:on_success`, `:on_failure`, and `:on_error`.
      def callbacks
        {
          on_success: method(:respond_with_success),
          on_failure: method(:respond_with_failure),
          on_error: method(:respond_with_error),
        }
      end

      private

      # Responds to a successful request with a wire-encoded String payload, or replies 500 if unencoded.
      #
      # @param wrapper [MessageWrapper] Wrapped request message.
      # @param result [Dry::Monads::Success] Successful handler result.
      #
      # @return [void]
      def respond_with_success(wrapper, result)
        payload = result.value!
        return wrapper.respond(payload) if payload.is_a?(String)

        err = { code: '500', description: "Unencoded non-String response payload (#{payload.class}): register a CodecMiddleware", data: '' }
        @failure_log_policy.call(err)
        wrapper.respond_with_error(err)
      end

      # Responds to a failed request with the normalized failure payload.
      #
      # @param wrapper [MessageWrapper] Wrapped request message.
      # @param result [Dry::Monads::Failure] Failed handler result.
      #
      # @return [void]
      def respond_with_failure(wrapper, result)
        @failure_log_policy.call(result.failure)
        wrapper.respond_with_error(normalize_failure_payload(result.failure))
      end

      # Normalizes Hash failures into the `{ code:, description:, data: }` shape expected by `NATS::Service::ErrorWrapper`.
      #
      # @param failure [Object] Unwrapped failure payload.
      #
      # @return [Object]
      def normalize_failure_payload(failure)
        return failure unless failure.is_a?(Hash)

        sym = failure.transform_keys { |k| k.respond_to?(:to_sym) ? k.to_sym : k }
        desc = sym.values_at(:description, :error, :message).compact.first || failure
        { code: (sym[:code] || '500').to_s, description: desc.to_s, data: serialize_error_data(sym[:data]) }
      end

      # Serializes optional structured error data for `NATS::Service::Request#respond_with_error`.
      #
      # Falls back to `data.to_s` if JSON serialization fails (e.g. `Float::NAN` or custom `to_json` errors).
      #
      # @param data [Object, nil] Optional failure data payload.
      #
      # @return [String]
      def serialize_error_data(data)
        return '' if data.nil?
        return data if data.is_a?(String)

        JSON.generate(data)
      rescue StandardError
        data.to_s
      end

      # Responds to a request with an exception payload after an unhandled error.
      #
      # @param wrapper [MessageWrapper] Wrapped request message.
      # @param error [StandardError] The unhandled exception.
      #
      # @return [void]
      def respond_with_error(wrapper, error)
        wrapper.respond_with_error(error)
      end
    end
  end
end
