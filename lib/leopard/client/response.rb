# frozen_string_literal: true

module Rubyists
  module Leopard
    class Client
      # Uniform successful response returned inside `Dry::Monads::Success` by {Client#call}.
      Response = Struct.new(
        :data,
        :headers,
        :raw,
        :transport,
        :subject,
        :msg_id,
        keyword_init: true,
      ) do
        # Returns a copy of this response with selected fields replaced (for middleware transforms).
        #
        # @param overrides [Hash] Fields to override on the copied response.
        #
        # @return [Response] New response struct with updated fields.
        def with(**overrides)
          self.class.new(**to_h, **overrides)
        end
      end

      # Uniform error response returned inside `Dry::Monads::Failure` by {Client#call}.
      ErrorResponse = Struct.new(
        :code,
        :description,
        :data,
        :headers,
        :raw,
        :transport,
        :subject,
        :msg_id,
        keyword_init: true,
      ) do
        # Returns a copy of this error response with selected fields replaced (for codec middleware transforms).
        #
        # @param overrides [Hash] Fields to override on the copied error response.
        #
        # @return [ErrorResponse] New error response struct with updated fields.
        def with(**overrides)
          self.class.new(**to_h, **overrides)
        end
      end
    end
  end
end
