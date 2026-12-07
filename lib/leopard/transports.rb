# frozen_string_literal: true

require_relative 'errors'
require_relative 'transports/service_api'
require_relative 'transports/jetstream'

module Rubyists
  module Leopard
    # Registry and resolution helpers for Leopard worker transports.
    module Transports
      # Default transport used when a listener does not declare one.
      DEFAULT = :service_api

      # Supported transport implementations keyed by canonical name.
      REGISTRY = {
        service_api: ServiceApi,
        jetstream: JetStream,
      }.freeze

      # Normalizes and validates a transport identifier.
      #
      # @param name [Symbol, String] Transport identifier.
      #
      # @return [Symbol] The canonical transport key.
      # @raise [ConfigurationError] If the transport identifier is not registered.
      def self.normalize(name)
        key = name.to_sym
        return key if REGISTRY.key?(key)

        raise ConfigurationError, "Unknown transport: #{name.inspect}. Supported transports: #{REGISTRY.keys.join(', ')}"
      rescue NoMethodError
        raise ConfigurationError, "Unknown transport: #{name.inspect}. Supported transports: #{REGISTRY.keys.join(', ')}"
      end

      # Returns the transport adapter class for the given identifier.
      #
      # @param name [Symbol, String] Transport identifier.
      #
      # @return [Class] The registered transport adapter class.
      # @raise [ConfigurationError] If the transport identifier is not registered.
      def self.fetch(name)
        REGISTRY.fetch(normalize(name))
      end
    end
  end
end
