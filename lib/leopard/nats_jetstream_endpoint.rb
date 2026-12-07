# frozen_string_literal: true

require_relative 'errors'

module Rubyists
  module Leopard
    # Characters disallowed in NATS JetStream durable consumer names.
    INVALID_DURABLE_CHARS = /[^A-Za-z0-9_-]+/

    # Configuration for a Leopard JetStream pull-consumer endpoint.
    NatsJetstreamEndpoint = Struct.new(
      :name,
      :stream,
      :subject,
      :durable,
      :consumer,
      :batch,
      :fetch_timeout,
      :nak_delay,
      :ack_mode,
      :ack_sync_timeout,
      :in_progress_interval,
      :handler,
      keyword_init: true,
    ) do
      # Resolves and validates a NATS-safe durable consumer name for an endpoint.
      #
      # Durable consumers are required in this version; passing `durable: false` raises
      # {ConfigurationError} while keeping the option shape open for future non-durable support.
      #
      # @param name [Symbol, String] Endpoint name.
      # @param subject [Symbol, String, nil] Resolved JetStream subject.
      # @param durable [String, Symbol, Boolean, nil] Explicit durable name, `true`/`nil` to derive, or `false`.
      #
      # @return [String] Validated NATS durable consumer name.
      # @raise [ConfigurationError] If `durable: false` is passed or the resolved durable name is empty.
      def self.resolve_durable_name(name:, subject:, durable:)
        raise ConfigurationError, "Non-durable JetStream consumers are not supported yet for endpoint #{name}" if durable == false
        return derive_durable_name(subject || name) if durable.nil? || durable == true

        validate_explicit_durable!(durable, name)
      end

      # Derives a sanitized NATS durable name from a subject or endpoint name.
      #
      # @param source [Symbol, String] Source subject or endpoint name.
      #
      # @return [String] Sanitized durable consumer name.
      # @raise [ConfigurationError] If no valid characters remain after sanitization.
      def self.derive_durable_name(source)
        sanitized = source.to_s.gsub(INVALID_DURABLE_CHARS, '-').gsub(/\A-+|-+\z/, '')
        raise ConfigurationError, "Could not derive a valid JetStream durable name from #{source.inspect}" if sanitized.empty?

        sanitized
      end

      # Validates an explicitly configured durable consumer name.
      #
      # @param durable [String, Symbol] Explicit durable name.
      # @param name [Symbol, String] Endpoint name for error reporting.
      #
      # @return [String] The validated durable name.
      # @raise [ConfigurationError] If the explicit durable name is blank.
      def self.validate_explicit_durable!(durable, name)
        value = durable.to_s.strip
        raise ConfigurationError, "Invalid JetStream durable name #{durable.inspect} for endpoint #{name}" if value.empty?

        value
      end
    end
  end
end
