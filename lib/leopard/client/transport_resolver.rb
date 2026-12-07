# frozen_string_literal: true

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
          @resolution_ttl = resolution_ttl
          @clock = clock
          @cache = {}
          @mutex = Mutex.new
        end

        # Returns the resolved transport (`:jetstream` or `:service_api`) for a subject.
        #
        # Only the first call per subject queries JetStream unless invalidated or expired.
        #
        # @param subject [String] Fully resolved NATS subject.
        #
        # @return [Symbol] `:jetstream` or `:service_api`.
        def resolve(subject)
          cached = cached_transport(subject)
          return cached if cached

          transport, reason = probe_subject(subject)
          store_transport(subject, transport)
          log_resolution(subject, transport, reason)
          transport
        end

        # Removes a cached subject entry so the next call re-probes JetStream.
        #
        # @param subject [String] Subject to invalidate.
        # @param reason [String, nil] Optional reason logged for diagnostics.
        #
        # @return [void]
        def invalidate(subject, reason: nil)
          removed = @mutex.synchronize { @cache.delete(subject) }
          return unless removed

          @logger.info 'Invalidated cached client transport', subject:, reason:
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
          @mutex.synchronize { @cache.clear }
        end

        private

        # Looks up a valid cached transport for a subject, or returns `nil` on miss/expiry.
        #
        # @param subject [String] Subject key.
        #
        # @return [Symbol, nil] Cached transport or `nil`.
        def cached_transport(subject)
          return nil if @resolution_ttl == false

          @mutex.synchronize do
            entry = @cache[subject]
            return nil unless entry
            return entry[:transport] unless expired?(entry)

            @cache.delete(subject)
            nil
          end
        end

        # Saves a resolved transport in the thread-safe cache when caching is enabled.
        #
        # @param subject [String] Subject key.
        # @param transport [Symbol] Resolved transport symbol.
        #
        # @return [void]
        def store_transport(subject, transport)
          return if @resolution_ttl == false

          expires_at = @resolution_ttl ? @clock.call + @resolution_ttl : nil
          @mutex.synchronize { @cache[subject] = { transport:, expires_at: } }
        end

        # Reports whether a cache entry has passed its expiration timestamp.
        #
        # @param entry [Hash] Cached `{ transport:, expires_at: }` record.
        #
        # @return [Boolean] `true` when expired.
        def expired?(entry)
          entry[:expires_at] && @clock.call >= entry[:expires_at]
        end

        # Queries JetStream for a stream capturing `subject` to select the transport.
        #
        # @param subject [String] Fully resolved NATS subject.
        #
        # @return [Array(Symbol, String)] Selected transport and human-readable reason.
        def probe_subject(subject)
          stream = jetstream_client.find_stream_name_by_subject(subject)
          [:jetstream, "captured by stream #{stream}"]
        rescue NATS::JetStream::Error::NotFound
          [:service_api, 'no JetStream stream captures subject']
        rescue NATS::JetStream::Error::ServiceUnavailable, NATS::IO::NoRespondersError
          [:service_api, 'JetStream unavailable']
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
