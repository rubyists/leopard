# frozen_string_literal: true

require 'securerandom'
require_relative '../nats_jetstream_reply_store'
require_relative 'reply_codec'
require_relative 'wire'

module Rubyists
  module Leopard
    class Client
      # Coordinates opt-in durable JetStream KV replies with a single per-client core-NATS inbox
      # subscription for live wake-ups, pre-publish KV short-circuiting, and duplicate/reconnect KV polling.
      class ReplyWatcher
        # @!attribute [r] client_id
        #
        #   @return [String] Unique identifier scoping this client's core-NATS notification inbox.
        attr_reader :client_id

        # Builds a durable reply coordinator for a {Client}.
        #
        # @param client [Object] Connected `NATS::Client` (used for both core-NATS notify inbox and JetStream KV).
        # @param logger [#warn, #error, nil] Optional logger.
        # @param client_id [String, nil] Optional stable client ID (auto-generated when omitted).
        # @param default_bucket [String, nil] Default reply KV bucket name.
        # @param default_ttl [Numeric, nil] Default reply KV bucket TTL in seconds.
        #
        # @return [void]
        def initialize(client:, logger: nil, client_id: nil, default_bucket: nil, default_ttl: nil)
          _ = logger
          @client = client
          @client_id = (client_id || "c#{SecureRandom.hex(8)}").to_s
          @default_bucket = (default_bucket || NatsJetstreamReplyStore::DEFAULT_BUCKET).to_s
          @default_ttl = (default_ttl || NatsJetstreamReplyStore::DEFAULT_TTL).to_f.ceil
          @notify_prefix = "_INBOX.leopard.#{@client_id}"
          @waiters = {}
          @subscription = nil
          @seq = 0
          @mutex = Mutex.new
        end

        # Normalizes and validates a per-call `reply:` option against this coordinator's defaults.
        #
        # @param subject [String] Fully resolved NATS subject.
        # @param msg_id [String] Call `Nats-Msg-Id`.
        # @param option [Boolean, Hash] Per-call `reply:` option.
        # @param check_before_publish [Boolean] Whether to check KV before publishing.
        #
        # @return [Hash{Symbol => Object}]
        def build_spec(subject, msg_id, option, check_before_publish: false)
          ReplyCodec.build_spec(subject, msg_id, option, default_bucket: @default_bucket, default_ttl: @default_ttl, check_before_publish:)
        end

        # Builds a reply spec and stamps durable reply headers onto `headers`.
        #
        # @param subject [String] Fully resolved NATS subject.
        # @param msg_id [String] Call `Nats-Msg-Id`.
        # @param option [Boolean, Hash] Per-call `reply:` option.
        # @param headers [Hash{String => String}] Mutable outbound headers.
        # @param check_before_publish [Boolean] Whether to check KV before publishing.
        #
        # @return [Hash{Symbol => Object}] Normalized reply spec.
        def attach_spec!(subject, msg_id, option, headers, check_before_publish: false)
          build_spec(subject, msg_id, option, check_before_publish:).tap { |spec| ReplyCodec.apply_headers!(headers, spec) }
        end

        # Short-circuits from KV when an explicit reply already exists, otherwise publishes with a
        # per-call core-NATS notify subject and awaits the live wake-up or KV fallback.
        #
        # @param request [Request] Outbound client request.
        # @param spec [Hash] Normalized reply spec.
        # @yield Publishes the request and returns a `Dry::Monads::Result`.
        #
        # @return [Dry::Monads::Result]
        def with_reply(request, spec)
          cached = pre_publish_reply(request, spec)
          return cached if cached

          notify_subject, queue = register_waiter(request)
          result = yield
          return result unless result.success? && result.value!.transport == :jetstream

          await_reply(request, spec, queue, duplicate: result.value!.data[:duplicate] == true)
        ensure
          unregister(notify_subject, queue) if notify_subject
        end

        # Polls KV directly for a reply (used on zero-gap cutovers or duplicate retries).
        #
        # @param request [Request] Outbound client request.
        # @param spec [Hash] Normalized reply spec.
        #
        # @return [Dry::Monads::Result]
        def poll(request, spec)
          entry = ReplyCodec.poll_for_entry(@client.jetstream, spec, request.timeout)
          entry ? decode(entry.value, request, entry) : ReplyCodec.timeout_failure(request, spec)
        rescue NATS::Error => e
          Wire.transport_failure(request, e)
        end

        # Reads a durable reply directly from NATS KV from any pod without needing a `client_id`.
        #
        # @param subject [String] Target NATS subject.
        # @param msg_id [String] Original `Nats-Msg-Id`.
        # @param bucket [String, nil] Reply KV bucket override.
        # @param key [String, nil] Explicit KV key override.
        #
        # @return [Dry::Monads::Result]
        def fetch(subject:, msg_id:, bucket: nil, key: nil)
          target_key = (key || ReplyCodec.reply_key_for(subject, msg_id)).to_s
          entry = @client.jetstream.key_value((bucket || @default_bucket).to_s).get(target_key)
          ReplyCodec.decode_payload(entry.value, subject:, msg_id:, raw: entry)
        rescue NATS::KeyValue::BucketNotFoundError, NATS::KeyValue::KeyNotFoundError => e
          ReplyCodec.fetch_error(subject, msg_id, e, code: :not_found)
        rescue NATS::Error => e
          ReplyCodec.fetch_error(subject, msg_id, e, code: e.is_a?(NATS::Timeout) ? :timeout : :transport_error)
        end

        # Unsubscribes the per-client core-NATS notification subscription and clears pending waiters.
        #
        # @return [void]
        def stop
          sub = @mutex.synchronize do
            @waiters.clear
            @subscription.tap { @subscription = nil }
          end
          sub&.unsubscribe
        rescue StandardError
          nil
        end

        private

        # Returns a decoded reply from KV before publishing if `check_before_publish` is enabled.
        #
        # Lets transient `NATS::Error` failures propagate so the caller never republishes blindly.
        #
        # @param request [Request] Outbound request.
        # @param spec [Hash] Normalized reply spec.
        #
        # @return [Dry::Monads::Result, nil]
        def pre_publish_reply(request, spec)
          return nil unless spec[:check_before_publish]

          entry = ReplyCodec.direct_get(@client.jetstream, spec)
          entry ? decode(entry.value, request, entry) : nil
        end

        # Lazily subscribes to the client's core-NATS inbox, registers a waiter, and stamps the notify header.
        #
        # @param request [Request] Outbound request.
        #
        # @return [Array(String, Queue), Array(nil, nil)]
        def register_waiter(request)
          return [nil, nil] unless @client.respond_to?(:subscribe)

          ensure_subscription
          notify_subject, queue = allocate_waiter
          request.headers[NatsJetstreamReplyStore::NOTIFY_SUBJECT_HEADER] = notify_subject
          [notify_subject, queue]
        end

        # Creates the single per-client core-NATS subscription on `_INBOX.leopard.<client_id>.*`.
        #
        # @return [void]
        def ensure_subscription
          return if @mutex.synchronize { !@subscription.nil? }

          sub = @client.subscribe("#{@notify_prefix}.*") { |msg| dispatch_notification(msg) }
          duplicate = @mutex.synchronize { @subscription ? true : (@subscription = sub) && false }
          sub.unsubscribe if duplicate
        end

        # Allocates a unique notify subject and waiter queue under the mutex.
        #
        # @return [Array(String, Queue)]
        def allocate_waiter
          @mutex.synchronize do
            subject = "#{@notify_prefix}.#{@seq += 1}"
            queue = Queue.new
            @waiters[subject] = queue
            [subject, queue]
          end
        end

        # Routes an inbound core-NATS notification message to its waiting call queue.
        #
        # @param msg [NATS::Msg] Inbound notification message.
        #
        # @return [void]
        def dispatch_notification(msg) = @mutex.synchronize { @waiters[msg.subject] }&.push(msg)

        # Awaits a reply via KV polling (`duplicate: true` or no subscription) or core-NATS inbox with KV fallback.
        #
        # @param request [Request] Outbound request.
        # @param spec [Hash] Normalized reply spec.
        # @param queue [Queue, nil] Core-NATS waiter queue.
        # @param duplicate [Boolean] Whether JetStream deduplicated the publish.
        #
        # @return [Dry::Monads::Result]
        def await_reply(request, spec, queue, duplicate:)
          return poll(request, spec) if duplicate || queue.nil?

          msg = queue.pop(timeout: request.timeout)
          return decode(msg.data, request, msg) if msg

          entry = ReplyCodec.direct_get(@client.jetstream, spec)
          entry ? decode(entry.value, request, entry) : ReplyCodec.timeout_failure(request, spec)
        rescue NATS::Error => e
          Wire.transport_failure(request, e)
        end

        # Decodes a JSON reply payload in the context of `request`.
        #
        # @param raw_json [String] JSON reply envelope.
        # @param request [Request] Outbound request.
        # @param raw [Object] Underlying NATS message or KV entry.
        #
        # @return [Dry::Monads::Result]
        def decode(raw_json, request, raw) = ReplyCodec.decode_payload(raw_json, subject: request.subject, msg_id: request.msg_id, raw:)

        # Removes a registered notify waiter if still active.
        #
        # @param subject [String] Waiter subject key.
        # @param queue [Queue] Waiter queue instance.
        #
        # @return [void]
        def unregister(subject, queue) = @mutex.synchronize { @waiters.delete(subject) if @waiters[subject].equal?(queue) }
      end
    end
  end
end
