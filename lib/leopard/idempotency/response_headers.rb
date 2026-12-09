# frozen_string_literal: true

require_relative '../middleware'

module Rubyists
  module Leopard
    module Idempotency
      # Captures and restores non-internal response headers added or changed during idempotent execution.
      module ResponseHeaders
        module_function

        # Snapshots inbound header names (lowercased) and duplicated values before downstream middleware runs.
        #
        # @param headers [Hash, nil] Inbound wrapper headers hash.
        #
        # @return [Hash{String => Object}, nil]
        def snapshot(headers)
          return nil unless headers.is_a?(Hash)

          headers.each_with_object({}) { |(k, v), acc| acc[k.to_s.downcase] = v.is_a?(String) ? v.dup : v }
        end

        # Returns only non-internal headers added or modified compared to `before`.
        #
        # @param before [Hash, nil] Snapshot returned by {.snapshot}.
        # @param after [Hash, nil] Wrapper headers hash after downstream execution.
        #
        # @return [Hash{String => Object}]
        def changed(before, after)
          return {} unless before && after.is_a?(Hash)

          after.each_with_object({}) do |(name, value), diff|
            key = name.to_s.downcase
            next if Middleware.internal_header?(name) || (before.key?(key) && before[key] == value)

            diff[name.to_s] = value
          end
        end

        # Restores cached response headers onto `headers` without disturbing caller or transport headers.
        #
        # @param headers [Hash, nil] Retry wrapper headers hash.
        # @param cached [Hash, nil] Cached response headers from {.changed}.
        #
        # @return [void]
        def restore(headers, cached)
          return unless headers.is_a?(Hash) && cached.is_a?(Hash)

          cached.each do |name, value|
            next if Middleware.internal_header?(name)

            headers.delete_if { |existing, _| existing.to_s.casecmp?(name.to_s) }
            headers[name.to_s] = value
          end
        end
      end
    end
  end
end
