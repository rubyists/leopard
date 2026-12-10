# frozen_string_literal: true

require 'json'
require 'securerandom'
require 'timeout'
require_relative '../helper'
require Rubyists::Leopard.libroot / 'leopard/nats_api_server'

module IdempotencyBrokerHelpers
  NATS_URL = ENV.fetch('LEOPARD_NATS_URL', ENV.fetch('NATS_URI', 'nats://127.0.0.1:4222'))
  WAIT_TIMEOUT = 5
  NO_REDELIVERY_TIMEOUT = 1.5

  private

  def setup_kv_context
    @workers = []
    @streams = []
    @buckets = []
    @service_classes = []
    skip 'NATS JetStream broker not available' unless jetstream_available?

    @client = NATS.connect(uri: NATS_URL, reconnect: false, connect_timeout: 0.5, max_reconnect_attempts: 0)
    @jetstream = @client.jetstream
  end

  def teardown_kv_context
    @workers.reverse_each(&:stop)
    @buckets.reverse_each { |bucket| delete_kv_bucket(bucket) }
    @streams.reverse_each { |stream| @jetstream&.delete_stream(stream) }
    @service_classes.reverse_each { |klass| remove_service_class(klass) }
    @client&.close
  end

  def jetstream_available?
    nc = NATS.connect(uri: NATS_URL, reconnect: false, connect_timeout: 0.5, max_reconnect_attempts: 0)
    nc.jetstream.account_info
    nc.close
    true
  rescue StandardError
    false
  end

  def build_names
    token = SecureRandom.hex(4)
    {
      token:, stream: "IDEMP_#{token}", subject: "leopard_idemp.events.#{token}",
      durable: "idemp_consumer_#{token}", bucket: "idemp_kv_#{token}", service: "IdempService#{token}"
    }
  end

  def create_stream(names)
    @jetstream.add_stream(name: names[:stream], subjects: [names[:subject]])
    @streams << names[:stream]
  end

  def delete_kv_bucket(bucket)
    @jetstream&.delete_key_value(bucket)
  rescue NATS::JetStream::Error::NotFound
    nil
  end

  def pop_event(queue, timeout: WAIT_TIMEOUT)
    Timeout.timeout(timeout) { queue.pop }
  end

  def refute_event(queue, timeout: NO_REDELIVERY_TIMEOUT)
    Timeout.timeout(timeout) { queue.pop }

    flunk 'expected no additional execution'
  rescue Timeout::Error
    nil
  end

  def remove_service_class(klass)
    self.class.send(:remove_const, klass.name.split('::').last)
  rescue NameError
    nil
  end

  def wait_for_kv_reply(bucket, key)
    Timeout.timeout(WAIT_TIMEOUT) do
      loop do
        entry = fetch_kv_entry(bucket, key)
        return JSON.parse(entry.value) if entry

        sleep 0.05
      end
    end
  end

  def fetch_kv_entry(bucket, key)
    @jetstream.key_value(bucket).get(key)
  rescue NATS::KeyValue::BucketNotFoundError, NATS::KeyValue::KeyNotFoundError
    nil
  end
end

module IdempotencyListenerHelpers
  private

  def build_listener_class(names, transport:, lease_ttl: 30, &handler)
    @buckets << names[:bucket]
    klass = Class.new { include Rubyists::Leopard::NatsApiServer }
    klass.config.logger = SemanticLogger[:IdempotencyIntegration]
    self.class.const_set(names[:service], klass)
    @service_classes << klass
    opts = { bucket: names[:bucket], ttl: 60, lease_ttl: }
    klass.use(Rubyists::Leopard::IdempotencyMiddleware, **opts)
    configure_listener(klass, names, transport:, &handler)
    klass
  end

  def configure_listener(klass, names, transport:, &handler)
    klass.transport transport
    opts = transport == :jetstream ? js_endpoint_opts(names) : { subject: names[:subject] }
    klass.endpoint(:events, **opts, &handler)
  end

  def js_endpoint_opts(names)
    {
      subject: names[:subject], durable: names[:durable],
      consumer: { ack_wait: 1, max_deliver: 5 },
      batch: 1, fetch_timeout: 0.25, nak_delay: 0.2
    }
  end

  def start_worker(klass, names, wait_consumer: true)
    worker = klass.new
    worker.setup_worker(nats_url: IdempotencyBrokerHelpers::NATS_URL, service_opts: { name: names[:service], version: '1.0.0' })
    wait_for_consumer(names) if wait_consumer
    @workers << worker
    worker
  end

  def wait_for_consumer(names)
    Timeout.timeout(IdempotencyBrokerHelpers::WAIT_TIMEOUT) do
      loop do
        @jetstream.consumer_info(names[:stream], names[:durable])
        return
      rescue NATS::JetStream::Error::NotFound
        sleep 0.05
      end
    end
  end
end

class IdempotencyCrashAndRetryIntegrationTest < Minitest::Test
  include IdempotencyBrokerHelpers
  include IdempotencyListenerHelpers

  def setup = setup_kv_context
  def teardown = teardown_kv_context

  def test_redelivery_after_post_handler_pre_ack_crash_runs_side_effect_strictly_once
    executions = Queue.new
    ack_attempts = Queue.new
    names = build_names
    start_crash_simulating_worker(names, executions, ack_attempts)

    @jetstream.publish(names[:subject], JSON.generate(charge: 50), header: { 'Nats-Msg-Id' => "chg-#{names[:token]}" })

    assert_equal [1, :failed_ack, :acked], [pop_event(executions), pop_event(ack_attempts), pop_event(ack_attempts)]
    refute_event(executions)
  end

  def test_retryable_failure_releases_kv_claim_and_succeeds_on_redelivery
    attempts = Queue.new
    names = build_names
    create_stream(names)
    klass = build_listener_class(names, transport: :jetstream, &retry_once_handler(attempts))
    start_worker(klass, names)

    @jetstream.publish(names[:subject], JSON.generate(retry: true), header: { 'Nats-Msg-Id' => "rty-#{names[:token]}" })

    assert_equal [1, 2], [pop_event(attempts), pop_event(attempts)]
    refute_event(attempts)
  end

  def test_stale_in_progress_claim_is_recovered_via_cas_takeover
    executions = Queue.new
    names = build_names
    seed_stale_claim(names, "#{names[:durable]}/stale-#{names[:token]}")
    start_recovery_worker(names, executions)

    @jetstream.publish(names[:subject], JSON.generate(recover: true), header: { 'Nats-Msg-Id' => "stale-#{names[:token]}" })

    assert_equal 1, pop_event(executions)
    refute_event(executions)
  end

  def test_independent_consumers_sharing_bucket_each_process_same_event
    seen = Queue.new
    names = build_names
    create_stream(names)
    start_independent_consumers(names, seen)

    @jetstream.publish(names[:subject], JSON.generate(evt: 1), header: { 'Nats-Msg-Id' => "shared-#{names[:token]}" })

    assert_equal %w[audit billing], [pop_event(seen), pop_event(seen)].sort
  end

  private

  def start_crash_simulating_worker(names, executions, ack_attempts)
    create_stream(names)
    klass = build_listener_class(names, transport: :jetstream) do |msg|
      executions << msg.metadata.num_delivered
      Dry::Monads::Success(msg.data)
    end
    worker = klass.new
    install_fail_first_ack_sync(worker, ack_attempts)
    worker.setup_worker(nats_url: IdempotencyBrokerHelpers::NATS_URL)
    wait_for_consumer(names)
    @workers << worker
  end

  def install_fail_first_ack_sync(worker, ack_attempts)
    state = { failed: false }
    on_success_wrapper = build_fail_once_ack_callback(state, ack_attempts)
    worker.define_singleton_method(:process_transport_message) do |raw_msg, handler, callbacks|
      wrapped = callbacks.merge(on_success: ->(wrapper, res) { on_success_wrapper.call(callbacks[:on_success], wrapper, res) })
      super(raw_msg, handler, wrapped)
    end
  end

  def build_fail_once_ack_callback(state, ack_attempts)
    lambda do |orig, wrapper, result|
      unless state[:failed]
        state[:failed] = true
        ack_attempts << :failed_ack
        raise 'simulated crash before ack_sync'
      end

      orig.call(wrapper, result)
      ack_attempts << :acked
    end
  end

  def retry_once_handler(attempts)
    lambda do |msg|
      attempts << msg.metadata.num_delivered
      return Dry::Monads::Failure('transient') if msg.metadata.num_delivered == 1

      Dry::Monads::Success(msg.data)
    end
  end

  def seed_stale_claim(names, key)
    kv = @jetstream.create_key_value(bucket: names[:bucket], ttl: 60)
    kv.create(key, JSON.generate('status' => 'in_progress', 'expires_at' => Time.now.to_f - 10))
  end

  def start_recovery_worker(names, executions)
    create_stream(names)
    klass = build_listener_class(names, transport: :jetstream, lease_ttl: 5) do |msg|
      executions << msg.metadata.num_delivered
      Dry::Monads::Success(msg.data)
    end
    start_worker(klass, names)
  end

  def start_independent_consumers(names, seen)
    %w[billing audit].each do |role|
      role_names = names.merge(durable: "#{role}_#{names[:token]}", service: "#{names[:service]}#{role.capitalize}")
      klass = build_listener_class(role_names, transport: :jetstream) { |msg| (seen << role) && Dry::Monads::Success(msg.data) }
      start_worker(klass, role_names)
    end
  end
end

class IdempotencyServiceApiIntegrationTest < Minitest::Test
  include IdempotencyBrokerHelpers
  include IdempotencyListenerHelpers

  def setup = setup_kv_context
  def teardown = teardown_kv_context

  def test_service_api_replays_cached_result_for_duplicate_nats_msg_id
    executions = Queue.new
    names = build_names
    start_service_api_worker(names, executions)
    r1, r2 = send_duplicate_requests(names)

    assert_equal [{ 'processed' => 42 }, { 'processed' => 42 }], [r1, r2]
    assert_equal "req-#{names[:token]}", pop_event(executions)
    refute_event(executions, timeout: 0.3)
  end

  def test_concurrent_workers_racing_on_same_msg_id_execute_handler_once
    executions = Queue.new
    names = build_names
    start_slow_service_api_worker(names, executions)
    send_concurrent_requests(names)

    assert_equal "race-#{names[:token]}", pop_event(executions)
    refute_event(executions, timeout: 0.3)
  end

  private

  def start_service_api_worker(names, executions)
    klass = build_listener_class(names, transport: :service_api) do |msg|
      executions << msg.msg_id
      Dry::Monads::Success(processed: msg.data['id'])
    end
    start_worker(klass, names, wait_consumer: false)
  end

  def start_slow_service_api_worker(names, executions)
    klass = build_listener_class(names, transport: :service_api) do |msg|
      sleep 0.15
      executions << msg.msg_id
      Dry::Monads::Success(processed: msg.data['id'])
    end
    2.times { start_worker(klass, names, wait_consumer: false) }
  end

  def send_duplicate_requests(names)
    headers = { 'Nats-Msg-Id' => "req-#{names[:token]}" }
    Array.new(2) do
      resp = @client.request(names[:subject], JSON.generate(id: 42), header: headers, timeout: WAIT_TIMEOUT)
      JSON.parse(resp.data)
    end
  end

  def send_concurrent_requests(names)
    headers = { 'Nats-Msg-Id' => "race-#{names[:token]}" }
    Array.new(2) do
      Thread.new { @client.request(names[:subject], JSON.generate(id: 99), header: headers, timeout: WAIT_TIMEOUT) }
    end.each(&:join)
  end
end

class IdempotencyDurableReplyIntegrationTest < Minitest::Test
  include IdempotencyBrokerHelpers
  include IdempotencyListenerHelpers

  def setup = setup_kv_context
  def teardown = teardown_kv_context

  def test_replayed_completion_after_crash_populates_durable_kv_reply
    executions = Queue.new
    ack_attempts = Queue.new
    names = build_names
    reply_bucket = register_reply_bucket("idemp_rep_#{names[:token]}")
    start_crash_reply_worker(names, executions, ack_attempts)

    reply = publish_and_read(names[:subject], { charge: 50 }, reply_bucket, "cli1.#{names[:token]}")

    assert_equal({ 'status' => 'ok', 'data' => '{"charged":50}', 'headers' => { 'Content-Type' => 'application/json' } }, reply)
    assert_equal [1, :failed, :acked], [pop_event(executions), pop_event(ack_attempts), pop_event(ack_attempts)]
    refute_event(executions)
  end

  def test_retried_caller_with_new_reply_key_receives_cached_idempotent_result
    executions = Queue.new
    names = build_names
    reply_bucket = register_reply_bucket("idemp_rep_#{names[:token]}")
    start_custom_key_worker(names, executions)

    r1 = publish_and_read(names[:subject], { order_id: 'ord-99', charge: 99 }, reply_bucket, "cli1.#{names[:token]}")
    r2 = publish_and_read(names[:subject], { order_id: 'ord-99', charge: 99 }, reply_bucket, "cli2.#{names[:token]}")

    expected = { 'status' => 'ok', 'data' => '{"charged":99}', 'headers' => { 'Content-Type' => 'application/json' } }

    assert_equal [expected, expected], [r1, r2]
    assert_equal 'ord-99', pop_event(executions)
    refute_event(executions)
  end

  private

  def register_reply_bucket(name)
    @buckets << name
    name
  end

  def publish_with_reply(subject, payload, msg_id, bucket, key)
    header = { 'Nats-Msg-Id' => msg_id, 'Leopard-Reply-Bucket' => bucket, 'Leopard-Reply-Key' => key, 'Leopard-Reply-TTL' => '60' }
    @jetstream.publish(subject, JSON.generate(payload), header:)
  end

  def publish_and_read(subject, payload, bucket, key)
    publish_with_reply(subject, payload, "msg-#{key}", bucket, key)
    wait_for_kv_reply(bucket, key)
  end

  def start_crash_reply_worker(names, executions, ack_attempts)
    create_stream(names)
    klass = build_listener_class(names, transport: :jetstream) do |msg|
      executions << msg.metadata.num_delivered
      Dry::Monads::Success(charged: msg.data['charge'])
    end
    worker = klass.new
    install_fail_first_on_success(worker, ack_attempts)
    worker.setup_worker(nats_url: IdempotencyBrokerHelpers::NATS_URL)
    wait_for_consumer(names)
    @workers << worker
  end

  def install_fail_first_on_success(worker, ack_attempts)
    state = { failed: false }
    wrapper_fn = build_fail_once_callback(state, ack_attempts)
    worker.define_singleton_method(:process_transport_message) do |raw_msg, handler, callbacks|
      super(raw_msg, handler, callbacks.merge(on_success: ->(w, r) { wrapper_fn.call(callbacks[:on_success], w, r) }))
    end
  end

  def build_fail_once_callback(state, ack_attempts)
    lambda do |orig, wrapper, result|
      unless state[:failed]
        state[:failed] = true
        ack_attempts << :failed
        raise 'simulated crash before reply write and ack'
      end
      orig.call(wrapper, result)
      ack_attempts << :acked
    end
  end

  def start_custom_key_worker(names, executions)
    create_stream(names)
    @buckets << names[:bucket]
    klass = build_custom_key_class(names, executions)
    start_worker(klass, names)
  end

  def build_custom_key_class(names, executions)
    klass = Class.new { include Rubyists::Leopard::NatsApiServer }
    klass.config.logger = SemanticLogger[:IdempotencyIntegration]
    self.class.const_set(names[:service], klass)
    @service_classes << klass
    klass.use(Rubyists::Leopard::IdempotencyMiddleware, bucket: names[:bucket], ttl: 60, key: ->(msg) { msg.data['order_id'] })
    configure_listener(klass, names, transport: :jetstream, &order_charge_handler(executions))
    klass
  end

  def order_charge_handler(executions)
    lambda do |msg|
      executions << msg.data['order_id']
      Dry::Monads::Success(charged: msg.data['charge'])
    end
  end
end
