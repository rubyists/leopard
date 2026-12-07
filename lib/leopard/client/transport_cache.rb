# frozen_string_literal: true

module Rubyists
  module Leopard
    class Client
      # Thread-safe subject-to-transport cache with per-subject single-flight coordination
      # and monotonic generation guards against stale in-flight probe writes.
      class TransportCache
        # Builds a thread-safe transport cache.
        #
        # @param ttl [Numeric, false, nil] `nil` caches forever, numeric expires after TTL seconds, `false` disables caching.
        # @param clock [#call] Callable returning current epoch seconds.
        #
        # @return [void]
        def initialize(ttl: nil, clock: -> { Time.now.to_f })
          @ttl = ttl
          @clock = clock
          @entries = {}
          @generations = Hash.new(0)
          @global_generation = 0
          @in_flight = {}
          @mutex = Mutex.new
        end

        # Returns `true` when caching is disabled (`ttl == false`).
        #
        # @return [Boolean]
        def disabled?
          @ttl == false
        end

        # Returns a cached transport or claims the single-flight probe slot for `subject`.
        #
        # @param subject [String] Target NATS subject.
        #
        # @return [Array(Symbol, nil, nil), Array(nil, Array<Integer>, ConditionVariable)]
        def fetch_or_claim(subject)
          @mutex.synchronize do
            loop do
              cached = fetch_valid_entry(subject)
              return [cached, nil, nil] if cached
              return claim_slot(subject) unless @in_flight[subject]

              @in_flight[subject].wait(@mutex)
            end
          end
        end

        # Writes a probe result if the subject's generation did not advance while probing, then wakes waiters.
        #
        # @param subject [String] Target NATS subject.
        # @param generation [Array<Integer>] Pre-probe generation snapshot.
        # @param transport [Symbol] Probed transport.
        # @param cond [ConditionVariable] Waiter condition variable for this probe.
        #
        # @return [Boolean] `true` if the entry was written to cache.
        def complete_claim(subject, generation, transport, cond)
          @mutex.synchronize do
            fresh = current_generation(subject) == generation
            write_entry(subject, transport) if fresh
            clear_slot(subject, cond)
            fresh
          end
        end

        # Releases a single-flight probe slot after an error so waiting callers are never stranded.
        #
        # @param subject [String] Target NATS subject.
        # @param cond [ConditionVariable] Waiter condition variable for this probe.
        #
        # @return [void]
        def release_claim(subject, cond)
          @mutex.synchronize { clear_slot(subject, cond) }
        end

        # Deletes a cached subject entry and advances its generation.
        #
        # @param subject [String] Subject to invalidate.
        #
        # @return [Hash, nil] Removed cache entry, or `nil` when absent.
        def delete(subject)
          @mutex.synchronize do
            @generations[subject] += 1
            @entries.delete(subject)
          end
        end

        # Unconditionally writes an observed transport for `subject` and advances its generation.
        #
        # @param subject [String] Target NATS subject.
        # @param transport [Symbol] Observed transport.
        #
        # @return [Symbol]
        def write(subject, transport)
          @mutex.synchronize do
            @generations[subject] += 1
            write_entry(subject, transport) unless disabled?
          end
          transport
        end

        # Clears all cached entries and advances the global generation.
        #
        # @return [void]
        def clear!
          @mutex.synchronize do
            @global_generation += 1
            @entries.clear
          end
        end

        private

        # Allocates a single-flight probe slot (must be called while holding `@mutex`).
        #
        # @param subject [String] Target subject.
        #
        # @return [Array(nil, Array<Integer>, ConditionVariable)]
        def claim_slot(subject)
          cond = ConditionVariable.new
          @in_flight[subject] = cond
          [nil, current_generation(subject), cond]
        end

        # Removes an in-flight slot if still owned by `cond` and broadcasts to waiters.
        #
        # @param subject [String] Target subject.
        # @param cond [ConditionVariable] Slot owner condition variable.
        #
        # @return [void]
        def clear_slot(subject, cond)
          @in_flight.delete(subject) if @in_flight[subject].equal?(cond)
          cond.broadcast
        end

        # Returns a non-expired cached transport (must be called while holding `@mutex`).
        #
        # @param subject [String] Subject key.
        #
        # @return [Symbol, nil]
        def fetch_valid_entry(subject)
          entry = @entries[subject]
          return nil unless entry
          return entry[:transport] unless entry[:expires_at] && @clock.call >= entry[:expires_at]

          @entries.delete(subject)
          nil
        end

        # Stores a cache entry with optional expiry (must be called while holding `@mutex`).
        #
        # @param subject [String] Subject key.
        # @param transport [Symbol] Resolved transport.
        #
        # @return [void]
        def write_entry(subject, transport)
          @entries[subject] = { transport:, expires_at: @ttl ? @clock.call + @ttl : nil }
        end

        # Returns the composite generation token for `subject` (must be called while holding `@mutex`).
        #
        # @param subject [String] Subject key.
        #
        # @return [Array<Integer>]
        def current_generation(subject)
          [@global_generation, @generations[subject]]
        end
      end
    end
  end
end
