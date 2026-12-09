# frozen_string_literal: true

require_relative 'transport_cache'

module Rubyists
  module Leopard
    class Client
      # Resolves `:jetstream` vs `:service_api` per subject and caches lookups persistently by default.
      class TransportResolver
        # Builds a subject-to-transport resolver.
        #
        # @param jetstream [#call, Object] `NATS::JetStream` client or zero-arg proc returning one.
        # @param logger [#info] Logger used to announce first-time resolution and invalidations.
        # @param resolution_ttl [Numeric, false, nil] `nil` caches forever, numeric expires after TTL seconds, `false` disables cache.
        # @param clock [#call] Callable returning current epoch seconds (injectable for tests).
        #
        # @return [void]
        def initialize(jetstream:, logger:, resolution_ttl: nil, clock: -> { Time.now.to_f })
          @jetstream = jetstream
          @logger = logger
          @cache = TransportCache.new(ttl: resolution_ttl, clock:)
        end

        # Returns the resolved transport (`:jetstream` or `:service_api`) for a subject.
        #
        # Only the first call per subject queries JetStream unless invalidated or expired.
        #
        # @param subject [String] Fully resolved NATS subject.
        #
        # @return [Symbol] `:jetstream` or `:service_api`.
        def resolve(subject)
          return resolve_uncached(subject) if @cache.disabled?

          cached, generation, cond = @cache.fetch_or_claim(subject)
          return cached if cached

          execute_probe(subject, generation, cond)
        end

        # Removes a cached subject entry so the next call re-probes JetStream.
        #
        # @param subject [String] Subject to invalidate.
        # @param reason [String, nil] Optional reason logged for diagnostics.
        #
        # @return [void]
        def invalidate(subject, reason: nil)
          return unless @cache.delete(subject)

          @logger.info 'Invalidated cached client transport', subject:, reason:
        end

        # Stores an observed transport for a subject and advances its generation.
        #
        # @param subject [String] Subject to update.
        # @param transport [Symbol] Observed transport (`:jetstream` or `:service_api`).
        # @param reason [String] Human-readable reason logged for diagnostics.
        #
        # @return [Symbol] The stored transport.
        def update(subject, transport, reason:)
          @cache.write(subject, transport)
          log_resolution(subject, transport, reason)
          transport
        end

        # Verifies that JetStream captures `subject` (optionally matching `expected_stream`) and updates the cache.
        #
        # @param subject [String] Subject to verify.
        # @param expected_stream [String, nil] Optional stream name reported by a candidate PubAck.
        #
        # @return [Boolean] `true` if JetStream confirmed a matching stream captures `subject`.
        def confirm_jetstream(subject, expected_stream: nil)
          stream = jetstream_client.find_stream_name_by_subject(subject)
          return false if expected_stream && stream != expected_stream

          update(subject, :jetstream, reason: "captured by stream #{stream}")
          true
        rescue NATS::Error
          false
        end

        # Invalidates a subject and re-probes; leaves it uncached if the resolved transport did not change.
        #
        # @param subject [String] Subject to re-probe.
        # @param previous [Symbol] Previously cached transport.
        # @param reason [String] Error code or reason that triggered invalidation.
        #
        # @return [Symbol, nil] New transport if it changed, or `nil` when unchanged (left uncached).
        def re_resolve(subject, previous:, reason:)
          invalidate(subject, reason:)
          resolved = resolve(subject)
          return resolved unless resolved == previous

          invalidate(subject, reason: 'transport unchanged after error')
          nil
        end

        # Clears all cached subject-to-transport mappings.
        #
        # @return [void]
        def clear!
          @cache.clear!
        end

        private

        # Resolves a subject directly when caching is disabled (`resolution_ttl: false`).
        #
        # @param subject [String] Target subject.
        #
        # @return [Symbol]
        def resolve_uncached(subject)
          transport, reason = probe_subject(subject)
          log_resolution(subject, transport, reason)
          transport
        end

        # Runs the network probe outside the cache mutex and commits if generation is unchanged.
        #
        # @param subject [String] Target subject.
        # @param generation [Array<Integer>] Pre-probe generation snapshot.
        # @param cond [ConditionVariable] Waiter condition variable for this subject.
        #
        # @return [Symbol] Resolved transport.
        def execute_probe(subject, generation, cond)
          transport, reason = probe_subject(subject)
          log_resolution(subject, transport, reason) if @cache.complete_claim(subject, generation, transport, cond)
          transport
        rescue StandardError
          @cache.release_claim(subject, cond)
          raise
        end

        # Queries JetStream for a stream capturing `subject` to select the transport.
        #
        # Only `NotFound` (live JetStream confirming no stream captures the subject) resolves to `:service_api`;
        # broker/JetStream outages (`ServiceUnavailable`, `NoRespondersError`) propagate so the subject stays uncached.
        #
        # @param subject [String] Fully resolved NATS subject.
        #
        # @return [Array(Symbol, String)] Selected transport and human-readable reason.
        def probe_subject(subject)
          stream = jetstream_client.find_stream_name_by_subject(subject)
          [:jetstream, "captured by stream #{stream}"]
        rescue NATS::JetStream::Error::NotFound
          [:service_api, 'no JetStream stream captures subject']
        end

        # Logs the first-time resolved transport and why it was chosen.
        #
        # @param subject [String] Fully resolved NATS subject.
        # @param transport [Symbol] Selected transport (`:jetstream` or `:service_api`).
        # @param reason [String] Human-readable selection reason.
        #
        # @return [void]
        def log_resolution(subject, transport, reason)
          @logger.info 'Resolved client transport', subject:, transport:, reason:
        end

        # Returns the underlying `NATS::JetStream` client.
        #
        # @return [Object] JetStream context.
        def jetstream_client
          @jetstream.respond_to?(:call) ? @jetstream.call : @jetstream
        end
      end
    end
  end
end
