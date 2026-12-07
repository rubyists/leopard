# frozen_string_literal: true

require 'securerandom'
require_relative '../nats_jetstream_reply_store'
require_relative 'reply_codec'
require_relative 'wire'

module Rubyists
  module Leopard
    class Client
      # Manages lazy per-`(client, bucket)` NATS KeyValue watchers for opt-in durable JetStream replies.
      class ReplyWatcher
        # Polling slice in seconds for `KeyWatcher#updates` so shutdown joins promptly.
        WATCH_POLL_TIMEOUT = 0.1

        # @!attribute [r] client_id
        #
        #   @return [String] Unique client prefix used for scoped KV reply keys and watchers.
        attr_reader :client_id

        # Builds a durable KV reply watcher for a {Client}.
        #
        # @param jetstream [#call, Object] `NATS::JetStream` client or zero-arg proc returning one.
        # @param logger [#warn, #error] Logger for watcher lifecycle errors.
        # @param client_id [String, nil] Optional stable client ID (auto-generated when omitted).
        # @param default_bucket [String] Default reply KV bucket name.
        # @param default_ttl [Numeric] Default reply KV bucket TTL in seconds.
        #
        # @return [void]
        def initialize(jetstream:, logger:, client_id: nil, default_bucket: nil, default_ttl: nil)
          @jetstream = jetstream
          @logger = logger
          @client_id = (client_id || "c#{SecureRandom.hex(8)}").to_s
          @default_bucket = (default_bucket || NatsJetstreamReplyStore::DEFAULT_BUCKET).to_s
          @default_ttl = (default_ttl || NatsJetstreamReplyStore::DEFAULT_TTL).to_f.ceil
          @watchers = {}
          @waiters = {}
          @mutex = Mutex.new
          @running = true
        end

        # Normalizes and validates a per-call `reply:` option against this watcher's defaults.
        #
        # @param msg_id [String] Call `Nats-Msg-Id`.
        # @param option [Boolean, Hash] Per-call `reply:` option.
        #
        # @return [Hash{Symbol => Object}]
        def build_spec(msg_id, option)
          ReplyCodec.build_spec(msg_id, option, client_id: @client_id, default_bucket: @default_bucket, default_ttl: @default_ttl)
        end

        # Registers a waiter, yields the publish block, and awaits the KV reply if published via JetStream.
        #
        # @param request [Request] Outbound client request.
        # @param spec [Hash] Normalized `{ bucket:, key:, ttl: }` reply spec.
        # @yield Publishes the request and returns a `Dry::Monads::Result`.
        #
        # @return [Dry::Monads::Result]
        def with_reply(request, spec)
          queue = register(bucket: spec[:bucket], key: spec[:key], ttl: spec[:ttl])
          result = yield
          return await(request, spec, queue) if result.success? && result.value!.transport == :jetstream

          unregister(bucket: spec[:bucket], key: spec[:key], queue:)
          result
        rescue StandardError
          unregister(bucket: spec[:bucket], key: spec[:key], queue:) if queue
          raise
        end

        # Registers a waiter queue for `[bucket, key]` and lazily starts the bucket's watcher if needed.
        #
        # @param bucket [String] Reply KV bucket name.
        # @param key [String] Reply KV key.
        # @param ttl [Integer] Bucket TTL in seconds when creating a missing bucket.
        #
        # @return [Queue] Queue receiving the `NATS::KeyValue::Entry` when written.
        def register(bucket:, key:, ttl:)
          ensure_watcher(bucket:, ttl:) if key.start_with?("#{@client_id}.")
          Queue.new.tap { |q| @mutex.synchronize { @waiters[[bucket, key]] = q } }
        end

        # Removes a registered waiter queue for `[bucket, key]`.
        #
        # @param bucket [String] Reply KV bucket name.
        # @param key [String] Reply KV key.
        # @param queue [Queue] Waiter queue to remove if still registered.
        #
        # @return [void]
        def unregister(bucket:, key:, queue:)
          @mutex.synchronize { @waiters.delete([bucket, key]) if @waiters[[bucket, key]].equal?(queue) }
        end

        # Waits up to `request.timeout` for a durable KV reply on `[bucket, key]`.
        #
        # @param request [Request] Outbound client request.
        # @param spec [Hash] Normalized `{ bucket:, key:, ttl: }` reply spec.
        # @param queue [Queue] Registered waiter queue.
        #
        # @return [Dry::Monads::Result]
        def await(request, spec, queue)
          entry = ReplyCodec.direct_get(jetstream_client, spec) || wait_for_entry(spec, queue, request.timeout)
          return ReplyCodec.timeout_failure(request, spec) unless entry

          ReplyCodec.decode_entry(entry, subject: request.subject, msg_id: request.msg_id)
        rescue NATS::Error => e
          Wire.transport_failure(request, e)
        ensure
          unregister(bucket: spec[:bucket], key: spec[:key], queue:)
        end

        # Reads a durable reply directly from NATS KV without registering a watcher.
        #
        # @param msg_id [String] Original `Nats-Msg-Id`.
        # @param bucket [String, nil] Reply KV bucket override.
        # @param key [String, nil] Explicit KV key override.
        # @param client_id [String, nil] Client ID used to derive the default key when `key:` is omitted.
        # @param subject [String, nil] Optional subject label for the returned {Response}.
        #
        # @return [Dry::Monads::Result]
        def fetch(msg_id:, bucket: nil, key: nil, client_id: nil, subject: nil)
          target_key = (key || ReplyCodec.reply_key_for(client_id || @client_id, msg_id)).to_s
          entry = jetstream_client.key_value((bucket || @default_bucket).to_s).get(target_key)
          ReplyCodec.decode_entry(entry, subject:, msg_id:)
        rescue NATS::KeyValue::BucketNotFoundError, NATS::KeyValue::KeyNotFoundError => e
          ReplyCodec.fetch_error(subject, msg_id, e, code: :not_found)
        rescue NATS::Error => e
          ReplyCodec.fetch_error(subject, msg_id, e, code: e.is_a?(NATS::Timeout) ? :timeout : :transport_error)
        end

        # Stops all active per-bucket KV watchers and joins their reader threads.
        #
        # @return [void]
        def stop
          active = @mutex.synchronize { (@running = false) || (@waiters.clear && @watchers.values.tap { @watchers.clear }) }
          active.each { |entry| stop_watcher_entry(entry) }
        end

        private

        # Ensures one lazy `kv.watch("<client_id>.>")` subscription exists for `bucket`.
        #
        # @param bucket [String] Reply KV bucket name.
        # @param ttl [Integer] Bucket TTL in seconds when creating a missing bucket.
        #
        # @return [void]
        def ensure_watcher(bucket:, ttl:)
          return if @mutex.synchronize { !@running || @watchers.key?(bucket) }

          kv = NatsJetstreamReplyStore.fetch_bucket(jetstream_client, bucket:, ttl:)
          install_watcher(bucket, kv.watch("#{@client_id}.>", ignore_deletes: true))
        end

        # Stores a newly opened bucket watcher or stops it if another thread raced ahead.
        #
        # @param bucket [String] Reply KV bucket name.
        # @param watcher [NATS::KeyWatcher] Active NATS KV watcher.
        #
        # @return [void]
        def install_watcher(bucket, watcher)
          installed = @mutex.synchronize do
            next false if !@running || @watchers.key?(bucket)

            @watchers[bucket] = { watcher:, thread: Thread.new { run_watch_loop(bucket, watcher) } }
          end
          watcher.stop unless installed
        end

        # Reads live KV updates for `bucket` and wakes any matching `[bucket, key]` waiter.
        #
        # @param bucket [String] Watched KV bucket name.
        # @param watcher [NATS::KeyWatcher] Active NATS KV watcher.
        #
        # @return [void]
        def run_watch_loop(bucket, watcher)
          while @running
            entry = next_watch_entry(watcher)
            @mutex.synchronize { @waiters[[bucket, entry.key]] }&.push(entry) if entry
          end
        end

        # Polls one update from `watcher`, returning `nil` on timeout or sentinel.
        #
        # @param watcher [NATS::KeyWatcher] Active NATS KV watcher.
        #
        # @return [NATS::KeyValue::Entry, nil]
        def next_watch_entry(watcher)
          watcher.updates(timeout: WATCH_POLL_TIMEOUT)
        rescue NATS::Timeout
          nil
        rescue StandardError => e
          @logger.warn('KV reply watcher error', error: e.message) if @running && @logger.respond_to?(:warn)
          nil
        end

        # Waits on `queue` until `timeout` expires, with a final `kv.get` fallback check.
        #
        # @param spec [Hash] Normalized `{ bucket:, key:, ttl: }` reply spec.
        # @param queue [Queue] Waiter queue.
        # @param timeout [Numeric] Max wait seconds.
        #
        # @return [NATS::KeyValue::Entry, nil]
        def wait_for_entry(spec, queue, timeout)
          return ReplyCodec.poll_for_entry(jetstream_client, spec, timeout) unless spec[:key].start_with?("#{@client_id}.")

          queue.pop(timeout:) || ReplyCodec.direct_get(jetstream_client, spec)
        end

        # Stops a single watcher entry and joins its background thread.
        #
        # @param entry [Hash] `{ watcher:, thread: }` record.
        #
        # @return [void]
        def stop_watcher_entry(entry)
          entry[:watcher].stop
        rescue StandardError
          nil
        ensure
          entry[:thread]&.join
        end

        # Returns the underlying `NATS::JetStream` client.
        #
        # @return [Object]
        def jetstream_client = @jetstream.respond_to?(:call) ? @jetstream.call : @jetstream
      end
    end
  end
end
