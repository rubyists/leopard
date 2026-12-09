# frozen_string_literal: true

require 'json'

module Rubyists
  module Leopard
    # Wraps a raw NATS message with parsed payload and convenience response helpers.
    class MessageWrapper
      # Header name used by NATS JetStream for publisher message deduplication.
      MSG_ID_HEADER = 'Nats-Msg-Id'

      # Header name specifying a NATS KV key for durable JetStream replies.
      REPLY_KEY_HEADER = 'Leopard-Reply-Key'

      # Header name overriding the NATS KV bucket for durable JetStream replies.
      REPLY_BUCKET_HEADER = 'Leopard-Reply-Bucket'

      # Header name hinting the TTL in seconds when creating a missing reply KV bucket.
      REPLY_TTL_HEADER = 'Leopard-Reply-TTL'

      # Header name carrying the caller's per-client core-NATS wake-up subject.
      NOTIFY_SUBJECT_HEADER = 'Leopard-Notify-Subject'

      # @!attribute [r] raw
      #
      # @return [NATS::Message] The original NATS message.
      attr_reader :raw
      #
      # @!attribute [rw] headers
      #
      # @return [Hash] The headers from the NATS message.
      attr_accessor :headers

      # @param nats_msg [NATS::Message] The NATS message to wrap.
      def initialize(nats_msg)
        @raw         = nats_msg
        @headers     = nats_msg.header.to_h
        @data_parsed = false
        @data        = nil
      end

      # Returns the decoded message payload, lazily parsing JSON unless a non-JSON `Content-Type` is set.
      #
      # @return [Object] The parsed payload, middleware-assigned value, or raw bytes.
      def data
        return @data if @data_parsed

        @data_parsed = true
        @data = json_content_type? ? parse_data(@raw.data) : @raw.data
      end

      # Replaces the decoded message payload (used by codec middleware such as Protobuf decoders).
      #
      # @param value [Object] Decoded payload object.
      #
      # @return [Object]
      def data=(value)
        @data_parsed = true
        @data = value
      end

      # Returns the NATS deduplication message ID (`Nats-Msg-Id` header), when present.
      #
      # @return [String, nil] The message ID header value, or `nil` when absent.
      def msg_id = header_value(MSG_ID_HEADER)

      # Returns the durable JetStream reply KV key (`Leopard-Reply-Key` header), when present.
      #
      # @return [String, nil]
      def reply_key = header_value(REPLY_KEY_HEADER)

      # Returns the durable JetStream reply KV bucket override (`Leopard-Reply-Bucket` header), when present.
      #
      # @return [String, nil]
      def reply_bucket = header_value(REPLY_BUCKET_HEADER)

      # Returns the durable JetStream reply TTL hint (`Leopard-Reply-TTL` header), when present.
      #
      # @return [String, nil]
      def reply_ttl = header_value(REPLY_TTL_HEADER)

      # Returns the caller's core-NATS notification subject (`Leopard-Notify-Subject` header), when present.
      #
      # @return [String, nil]
      def notify_subject = header_value(NOTIFY_SUBJECT_HEADER)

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
      # Also catches `NameError` for `:NotJSMessage` because `nats-pure` 2.5.0 raises an unqualified
      # `NotJSMessage` constant inside `NATS::JetStream::Msg::AckMethods#parse_metadata`.
      #
      # @param error [StandardError] The rescued exception.
      #
      # @return [Boolean] `true` if the error indicates a non-JetStream message.
      def not_jetstream_message_error?(error)
        return true if defined?(NATS::JetStream::Error::NotJSMessage) && error.is_a?(NATS::JetStream::Error::NotJSMessage)

        error.is_a?(NameError) && error.name == :NotJSMessage
      end

      # Reads a header value by exact name with a case-insensitive fallback.
      #
      # @param name [String] Canonical header name.
      #
      # @return [String, nil]
      def header_value(name)
        return headers[name] if headers.key?(name)

        headers.find { |k, _| k.to_s.casecmp?(name) }&.last
      end

      # Reports whether `headers` indicates JSON (or omits `Content-Type`, defaulting to JSON).
      #
      # @return [Boolean]
      def json_content_type?
        ct = headers.find { |k, _| k.to_s.casecmp?('content-type') }&.last.to_s.strip
        ct.empty? || ct.downcase.include?('json')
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
