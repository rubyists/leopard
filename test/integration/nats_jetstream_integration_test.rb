# frozen_string_literal: true

require 'json'
require 'securerandom'
require 'timeout'
require_relative '../helper'
require Rubyists::Leopard.libroot / 'leopard/nats_api_server'

module NatsJetstreamBrokerHelpers
  NATS_URL = ENV.fetch('LEOPARD_NATS_URL', ENV.fetch('NATS_URI', 'nats://127.0.0.1:4222'))
  WAIT_TIMEOUT = 5
  NO_REDELIVERY_TIMEOUT = 1.5

  private

  def setup_integration_context
    @workers = []
    @streams = []
    @service_classes = []
    skip 'NATS JetStream broker not available' unless jetstream_available?

    @client = NATS.connect(**nats_connect_options)
    @jetstream = @client.jetstream
  end

  def teardown_integration_context
    @workers.reverse_each(&:stop)
    @streams.reverse_each { |stream| @jetstream&.delete_stream(stream) }
    @service_classes.reverse_each { |klass| remove_service_class(klass) }
    @client&.close
  end

  def jetstream_available?
    nc = NATS.connect(**nats_connect_options)
    nc.jetstream.account_info
    nc.close
    true
  rescue StandardError
    false
  end

  def build_names
    token = SecureRandom.hex(4)
    {
      token:,
      stream: "EVENTS_#{token}",
      subject: "leopard_it.events.#{token}",
      durable: "events_consumer_#{token}",
      service: "JetstreamService#{token}",
    }
  end

  def publish(subject, payload, header: nil)
    @jetstream.publish(subject, JSON.generate(payload), header:)
  end

  def pop_event(queue, timeout: WAIT_TIMEOUT)
    Timeout.timeout(timeout) { queue.pop }
  end

  def refute_event(queue, timeout: NO_REDELIVERY_TIMEOUT)
    Timeout.timeout(timeout) { queue.pop }

    flunk 'expected no additional JetStream delivery'
  rescue Timeout::Error
    nil
  end

  def wait_for(timeout: WAIT_TIMEOUT)
    Timeout.timeout(timeout) do
      loop do
        return if yield

        sleep 0.05
      end
    end
  end

  def nats_connect_options
    {
      uri: NATS_URL,
      reconnect: false,
      connect_timeout: 0.5,
      max_reconnect_attempts: 0,
    }
  end
end

module NatsJetstreamServiceHelpers
  private

  def build_worker(names, middleware: nil, legacy: false, extra_opts: {}, &handler)
    create_stream(names)
    klass = build_service_class(names, middleware:, legacy:, extra_opts:, &handler)
    start_worker(klass, names)
  end

  def start_worker(klass, names, transport: nil)
    worker = klass.new
    worker.setup_worker(
      nats_url: NatsJetstreamBrokerHelpers::NATS_URL,
      service_opts: { name: names[:service], version: '1.0.0' },
      transport:,
    )
    wait_for_consumer(names) if transport == :jetstream || klass.transport == :jetstream || !klass.jetstream_endpoints.empty?
    @workers << worker
    worker
  end

  def create_stream(names, subjects: [names[:subject]])
    @jetstream.add_stream(name: names[:stream], subjects:)
    @streams << names[:stream]
  end

  def build_service_class(names, middleware: nil, legacy: false, extra_opts: {}, &handler)
    klass = new_service_class(names[:service], middleware:)
    opts = endpoint_options(names).merge(extra_opts)
    if legacy
      klass.jetstream_endpoint(:events, **opts, &handler)
    else
      klass.transport :jetstream
      klass.endpoint(:events, **opts, &handler)
    end
    klass
  end

  def new_service_class(service_name, middleware: nil)
    klass = Class.new do
      include Rubyists::Leopard::NatsApiServer

      config.logger = SemanticLogger[:JetstreamIntegration]
    end
    self.class.const_set(service_name, klass)
    @service_classes << klass
    klass.use(middleware) if middleware
    klass
  end

  def endpoint_options(names)
    {
      subject: names[:subject],
      durable: names[:durable],
      consumer: { ack_wait: 1, max_deliver: 5 },
      batch: 1,
      fetch_timeout: 0.25,
      nak_delay: 1,
    }
  end

  def build_tracking_middleware(queue)
    Class.new do
      define_method(:initialize) { |app| @app = app }
      define_method(:call) do |wrapper|
        queue << :middleware
        @app.call(wrapper)
      end
    end
  end

  def wait_for_consumer(names, durable: names[:durable])
    wait_for do
      @jetstream.consumer_info(names[:stream], durable)
      true
    rescue NATS::JetStream::Error::NotFound
      false
    end
  end

  def remove_service_class(klass)
    self.class.send(:remove_const, klass.name.split('::').last)
  rescue NameError
    nil
  end
end

class NatsJetstreamSuccessIntegrationTest < Minitest::Test
  include NatsJetstreamBrokerHelpers
  include NatsJetstreamServiceHelpers

  def setup = setup_integration_context
  def teardown = teardown_integration_context

  def test_top_level_transport_acks_sync_runs_middleware_and_skips_service_api
    tracker, names = build_success_flow

    publish(names[:subject], { ok: true }, header: { 'Nats-Msg-Id' => 'msg-1' })

    assert_equal [:middleware, [:handler, 'Rubyists::Leopard::MessageWrapper', 1, 'msg-1']],
      [pop_event(tracker), pop_event(tracker)]
    refute_event(tracker)
    assert_raises(NATS::IO::NoRespondersError) { @client.request("$SRV.PING.#{names[:service]}", '', timeout: 0.25) }
  end

  def test_legacy_jetstream_endpoint_emits_deprecation_and_still_processes
    tracker = Queue.new
    names = build_names
    assert_output('', /\[DEPRECATION\].*jetstream_endpoint/) do
      build_worker(names, legacy: true, &success_handler(tracker))
    end

    publish(names[:subject], { ok: true })

    assert_equal [:handler, 'Rubyists::Leopard::MessageWrapper', 1, nil], pop_event(tracker)
    refute_event(tracker)
  end

  private

  def build_success_flow
    tracker = Queue.new
    names = build_names
    middleware = build_tracking_middleware(tracker)
    build_worker(names, middleware:, &success_handler(tracker))
    [tracker, names]
  end

  def success_handler(tracker)
    lambda do |msg|
      tracker << [:handler, msg.class.name, msg.metadata.num_delivered, msg.msg_id]
      Dry::Monads::Success(msg.data)
    end
  end
end

class NatsJetstreamRetryIntegrationTest < Minitest::Test
  include NatsJetstreamBrokerHelpers
  include NatsJetstreamServiceHelpers

  def setup = setup_integration_context
  def teardown = teardown_integration_context

  def test_failure_naks_and_redelivers
    attempts = Queue.new
    names = build_names
    build_worker(names, &retry_handler(attempts))

    publish(names[:subject], { ok: false })

    assert_equal 1, pop_event(attempts)
    assert_equal 2, pop_event(attempts)
  end

  def test_exception_terms_without_redelivery
    attempts = Queue.new
    names = build_names
    build_worker(names) do |msg|
      attempts << msg.metadata.num_delivered
      raise 'boom'
    end
    publish(names[:subject], { ok: false })

    assert_equal 1, pop_event(attempts)
    refute_event(attempts)
  end

  private

  def retry_handler(attempts)
    lambda do |msg|
      attempts << msg.metadata.num_delivered
      return Dry::Monads::Failure('retry') if msg.metadata.num_delivered == 1

      Dry::Monads::Success(msg.data)
    end
  end
end

class NatsJetstreamExactlyOnceIntegrationTest < Minitest::Test
  include NatsJetstreamBrokerHelpers
  include NatsJetstreamServiceHelpers

  def setup = setup_integration_context
  def teardown = teardown_integration_context

  def test_slow_handler_stays_in_progress_and_processes_strictly_once
    attempts = Queue.new
    names = build_names
    create_stream(names)
    klass = build_service_class(names, &slow_once_handler(attempts))
    2.times { start_worker(klass, names) }

    publish(names[:subject], { slow: true })

    assert_equal 1, pop_event(attempts)
    refute_event(attempts)
  end

  def test_existing_consumer_ack_wait_drives_heartbeat_for_competing_workers
    attempts = Queue.new
    names = build_names
    precreate_short_ack_wait_consumer(names)
    klass = build_service_class(names, extra_opts: { consumer: nil }, &slow_once_handler(attempts))
    2.times { start_worker(klass, names) }

    publish(names[:subject], { existing: true })

    assert_equal 1, pop_event(attempts)
    refute_event(attempts)
  end

  def test_graceful_shutdown_drains_in_flight_message_before_ack_sync
    started, finished, names, worker = start_drain_worker

    publish(names[:subject], { drain: true })

    assert_equal 1, pop_event(started)
    stop_worker(worker)

    assert_equal 1, pop_event(finished)
    assert_zero_redeliveries_after_restart(names)
  end

  def test_duplicate_nats_msg_id_is_deduplicated_and_processed_once
    seen = Queue.new
    names = build_names
    msg_id = "dedup-#{names[:token]}"
    build_worker(names, &record_and_succeed_handler(seen))

    2.times { publish(names[:subject], { order: 1 }, header: { 'Nats-Msg-Id' => msg_id }) }

    assert_equal [msg_id, 1], pop_event(seen)
    refute_event(seen)
  end

  private

  def slow_once_handler(attempts)
    lambda do |msg|
      sleep 1.6
      attempts << msg.metadata.num_delivered
      Dry::Monads::Success(msg.data)
    end
  end

  def precreate_short_ack_wait_consumer(names)
    create_stream(names)
    @jetstream.add_consumer(
      names[:stream],
      { durable_name: names[:durable], filter_subject: names[:subject], ack_policy: 'explicit', ack_wait: 1, max_deliver: 5 },
    )
  end

  def start_drain_worker
    started = Queue.new
    finished = Queue.new
    names = build_names
    worker = build_worker(names, &slow_drain_handler(started, finished))
    [started, finished, names, worker]
  end

  def slow_drain_handler(started, finished)
    lambda do |msg|
      started << msg.metadata.num_delivered
      sleep 0.4
      finished << msg.metadata.num_delivered
      Dry::Monads::Success(msg.data)
    end
  end

  def stop_worker(worker)
    worker.stop
    @workers.delete(worker)
  end

  def record_and_succeed_handler(seen)
    lambda do |msg|
      seen << [msg.msg_id, msg.metadata.num_delivered]
      Dry::Monads::Success(msg.data)
    end
  end

  def assert_zero_redeliveries_after_restart(names)
    redelivered = Queue.new
    klass = build_service_class(names.merge(service: "#{names[:service]}Restart")) do |msg|
      redelivered << msg.metadata.num_delivered
      Dry::Monads::Success(msg.data)
    end
    start_worker(klass, names)

    refute_event(redelivered)
  end
end

class NatsJetstreamTransportSwitchIntegrationTest < Minitest::Test
  include NatsJetstreamBrokerHelpers
  include NatsJetstreamServiceHelpers

  def setup = setup_integration_context
  def teardown = teardown_integration_context

  def test_same_listener_switches_between_service_api_and_jetstream_with_shared_middleware
    tracker = Queue.new
    names = build_names
    klass = build_switchable_class(names, tracker)

    assert_service_api_mode(klass, names, tracker)
    assert_jetstream_mode(klass, names, tracker)
  end

  def test_grouped_endpoint_resolves_subject_and_durable_on_jetstream
    received = Queue.new
    names = build_names
    subject = "leopard_grp_#{names[:token]}.feline.sound"
    start_grouped_jetstream_worker(names, subject, received)

    publish(subject, { meow: true })

    assert_equal({ 'meow' => true }, pop_event(received))
  end

  private

  def start_grouped_jetstream_worker(names, subject, received)
    create_stream(names, subjects: [subject])
    worker = build_grouped_jetstream_class(names, received).new
    worker.setup_worker(nats_url: NatsJetstreamBrokerHelpers::NATS_URL)
    wait_for_consumer(names, durable: Rubyists::Leopard::NatsJetstreamEndpoint.derive_durable_name(subject))
    @workers << worker
  end

  def build_switchable_class(names, tracker)
    klass = new_service_class(names[:service], middleware: build_tracking_middleware(tracker))
    klass.endpoint(:events, **endpoint_options(names)) do |msg|
      tracker << [:handler, msg.data]
      Dry::Monads::Success(echo: msg.data)
    end
    klass
  end

  def assert_service_api_mode(klass, names, tracker)
    worker = start_worker(klass, names)
    resp = @client.request(names[:subject], JSON.generate(mode: 'service_api'), timeout: WAIT_TIMEOUT)

    assert_equal({ 'echo' => { 'mode' => 'service_api' } }, JSON.parse(resp.data))
    assert_equal :middleware, pop_event(tracker)
    assert_equal [:handler, { 'mode' => 'service_api' }], pop_event(tracker)
    worker.stop
    @workers.delete(worker)
  end

  def assert_jetstream_mode(klass, names, tracker)
    create_stream(names)
    start_worker(klass, names, transport: :jetstream)
    publish(names[:subject], { mode: 'jetstream' })

    assert_equal :middleware, pop_event(tracker)
    assert_equal [:handler, { 'mode' => 'jetstream' }], pop_event(tracker)
    refute_event(tracker)
  end

  def build_grouped_jetstream_class(names, received)
    klass = new_service_class(names[:service])
    klass.transport :jetstream, fetch_timeout: 0.25
    klass.group :"leopard_grp_#{names[:token]}"
    klass.group :feline, group: :"leopard_grp_#{names[:token]}"
    klass.endpoint(:sound, group: :feline) do |msg|
      received << msg.data
      Dry::Monads::Success(msg.data)
    end
    klass
  end
end

class NatsJetstreamDurableReplyIntegrationTest < Minitest::Test
  include NatsJetstreamBrokerHelpers
  include NatsJetstreamServiceHelpers

  def setup
    @buckets = []
    setup_integration_context
  end

  def teardown
    @workers.reverse_each(&:stop)
    @workers.clear
    @buckets.reverse_each { |bucket| delete_kv_bucket(bucket) }
    teardown_integration_context
  end

  def test_writes_durable_success_reply_to_kv_before_ack_sync
    names = build_names
    bucket = register_reply_bucket("js_replies_#{names[:token]}")
    build_worker(names) { |msg| Dry::Monads::Success(echoed: msg.data['amount']) }
    reply = publish_and_read_reply(names, bucket, "cli.#{names[:token]}", { amount: 42 })

    assert_equal({ 'status' => 'ok', 'data' => '{"echoed":42}', 'headers' => { 'Content-Type' => 'application/json' } }, reply)
    wait_for { @jetstream.consumer_info(names[:stream], names[:durable]).num_ack_pending.zero? }
  end

  def test_writes_durable_reply_after_retry_and_skips_premature_failure_reply
    names = build_names
    bucket = register_reply_bucket("js_replies_#{names[:token]}")
    reply_key = "cli.retry_#{names[:token]}"
    build_worker(names, extra_opts: { consumer: { max_deliver: 3 }, nak_delay: 0.1 }, &retry_once_handler)

    publish(names[:subject], { attempt: true }, header: reply_headers(reply_key, bucket))
    reply = wait_for_kv_reply(bucket, reply_key)

    assert_equal({ 'status' => 'ok', 'data' => '{"delivered":2}', 'headers' => { 'Content-Type' => 'application/json' } }, reply)
  end

  def test_writes_durable_error_reply_on_unhandled_exception_before_term
    names = build_names
    bucket = register_reply_bucket("js_replies_#{names[:token]}")
    reply_key = "cli.err_#{names[:token]}"
    build_worker(names) { |_| raise 'processor exploded' }

    publish(names[:subject], { boom: true }, header: reply_headers(reply_key, bucket))
    reply = wait_for_kv_reply(bucket, reply_key)

    assert_equal %w[error 500], reply.values_at('status', 'code')
    assert_equal 'processor exploded', reply['description']
  end

  private

  def retry_once_handler
    lambda do |msg|
      return Dry::Monads::Failure('transient') if msg.metadata.num_delivered == 1

      Dry::Monads::Success(delivered: msg.metadata.num_delivered)
    end
  end

  def reply_headers(key, bucket)
    { 'Leopard-Reply-Key' => key, 'Leopard-Reply-Bucket' => bucket, 'Leopard-Reply-TTL' => '60' }
  end

  def publish_and_read_reply(names, bucket, key, payload)
    publish(names[:subject], payload, header: reply_headers(key, bucket))
    wait_for_kv_reply(bucket, key)
  end

  def register_reply_bucket(name)
    @buckets << name
    name
  end

  def delete_kv_bucket(bucket)
    @jetstream&.delete_key_value(bucket)
  rescue NATS::JetStream::Error::NotFound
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
