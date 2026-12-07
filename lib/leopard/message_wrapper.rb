# frozen_string_literal: true

require 'json'

module Rubyists
  module Leopard
    # Wraps a raw NATS message with parsed payload and convenience response helpers.
    class MessageWrapper
      # Header name used by NATS JetStream for publisher message deduplication.
      MSG_ID_HEADER = 'Nats-Msg-Id'

      # @!attribute [r] raw
      #
      # @return [NATS::Message] The original NATS message.
      #
      # @!attribute [r] data
      #
      # @return [Object] The parsed data from the NATS message.
      attr_reader :raw, :data
      #
      # @!attribute [w] headers
      #
      # @return [Hash] The headers from the NATS message.
      attr_accessor :headers

      # @param nats_msg [NATS::Message] The NATS message to wrap.
      def initialize(nats_msg)
        @raw     = nats_msg
        @data    = parse_data(nats_msg.data)
        @headers = nats_msg.header.to_h
      end

      # Returns the NATS deduplication message ID (`Nats-Msg-Id` header), when present.
      #
      # @return [String, nil] The message ID header value, or `nil` when absent.
      def msg_id
        headers[MSG_ID_HEADER]
      end

      # Returns JetStream delivery metadata for JetStream messages, or `nil` for non-JetStream messages.
      #
      # @return [Object, nil] JetStream message metadata, or `nil` when unavailable.
      def metadata
        return nil unless raw.respond_to?(:metadata)

        raw.metadata
      rescue StandardError => e
        return nil if not_jetstream_message_error?(e)

        raise
      end

      # @param payload [Object] The payload to respond with.
      #
      # @return [void]
      def respond(payload)
        raw.header = headers unless headers.empty?
        raw.respond(serialize(payload))
      end

      # @param err [Object] The error payload to respond with.
      #
      # @return [void]
      def respond_with_error(err, &)
        raw.respond_with_error(err, &)
      end

      private

      # Checks whether an error indicates that a NATS message is not a JetStream delivery.
      #
      # @param error [StandardError] The rescued exception.
      #
      # @return [Boolean] `true` if the error is `NATS::JetStream::Error::NotJSMessage`.
      def not_jetstream_message_error?(error)
        defined?(NATS::JetStream::Error::NotJSMessage) && error.is_a?(NATS::JetStream::Error::NotJSMessage)
      end

      # Parses the raw data from the NATS message.
      # Assumes the data is in JSON format.
      # If parsing fails, it returns the raw string.
      #
      # @param raw [String] The raw data from the NATS message.
      #
      # @return [Object] The parsed data, or the raw string if parsing fails.
      def parse_data(raw)
        JSON.parse(raw)
      rescue JSON::ParserError
        raw
      end

      # Serializes the object to a JSON string if it is not already a string.
      # @param obj [Object] The object to serialize.
      #
      # @return [String] The serialized JSON string or the original string.
      def serialize(obj)
        obj.is_a?(String) ? obj : JSON.generate(obj)
      end
    end
  end
end
