# frozen_string_literal: true

require 'json'
require 'securerandom'
require 'timeout'
require_relative '../helper'
require Rubyists::Leopard.libroot / 'leopard/client'
require Rubyists::Leopard.libroot / 'leopard/nats_api_server'

module ClientIntegrationHelpers
  NATS_URL = ENV.fetch('LEOPARD_NATS_URL', ENV.fetch('NATS_URI', 'nats://127.0.0.1:4222'))
  WAIT_TIMEOUT = 5

  private

  def setup_client_context
    @workers = []
    @clients = []
    @streams = []
    @buckets = []
    @service_classes = []
    skip 'NATS JetStream broker not available' unless jetstream_available?

    @admin = NATS.connect(uri: NATS_URL, reconnect: false, connect_timeout: 0.5, max_reconnect_attempts: 0)
    @jetstream = @admin.jetstream
  end

  def teardown_client_context
    @clients.reverse_each(&:close)
    @workers.reverse_each(&:stop)
    cleanup_broker_resources
    @service_classes.reverse_each { |k| remove_service_class(k) }
    @admin&.close
  end

  def cleanup_broker_resources
    return unless @jetstream

    @buckets.reverse_each { |b| delete_kv_bucket(b) }
    @streams.reverse_each { |s| @jetstream.delete_stream(s) }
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
      token:, stream: "CLI_#{token}", subject: "leopard_cli.events.#{token}",
      durable: "cli_consumer_#{token}", bucket: "cli_kv_#{token}", service: "CliService#{token}"
    }
  end

  def new_client(**, &)
    client = Rubyists::Leopard::Client.new(nats_url: NATS_URL, logger: SemanticLogger[:ClientIntegration], **, &)
    @clients << client
    client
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

  def remove_service_class(klass)
    self.class.send(:remove_const, klass.name.split('::').last)
  rescue NameError
    nil
  end

  def wait_for_js_consumer(names)
    Timeout.timeout(WAIT_TIMEOUT) do
      loop do
        @jetstream.consumer_info(names[:stream], names[:durable])
        return
      rescue NATS::JetStream::Error::NotFound
        sleep 0.05
      end
    end
  end
end

class ClientAutoTransportIntegrationTest < Minitest::Test
  include ClientIntegrationHelpers

  def setup = setup_client_context
  def teardown = teardown_client_context

  def test_auto_derives_service_api_and_decodes_success_and_failure_responses
    names = build_names
    start_service_api_listener(names)
    client = new_client

    ok = client.call(names[:subject], { action: 'ok' })
    err = client.call(names[:subject], { action: 'fail' })

    assert_equal [:service_api, { 'status' => 'good' }], [ok.value!.transport, ok.value!.data]
    assert_predicate err, :failure?
    assert_equal '500', err.failure.code
  end

  def test_end_to_end_exactly_once_with_auto_jetstream_and_idempotency_middleware
    executions = Queue.new
    names = build_names
    msg_id = "pay-#{names[:token]}"
    start_exactly_once_jetstream_listener(names, executions)
    summary = send_duplicate_calls(new_client, names[:subject], msg_id)

    assert_equal [:jetstream, false, true], summary
    assert_equal msg_id, Timeout.timeout(WAIT_TIMEOUT) { executions.pop }
    assert_no_more_events(executions)
  end

  def test_self_heals_when_subject_migrates_from_service_api_to_jetstream
    names = build_names
    worker = start_service_api_listener(names)
    client = new_client

    outcomes = run_migration_sequence(client, worker, names)

    assert_equal %i[service_api no_responders jetstream], outcomes
  end

  private

  def run_migration_sequence(client, worker, names)
    first = client.call(names[:subject], { action: 'ok' })
    worker.stop
    @workers.delete(worker)
    missing = client.call(names[:subject], { during_cutover: true })
    create_stream(names)
    second = client.call(names[:subject], { migrated: true })
    [first.value!.transport, missing.failure.code, second.value!.transport]
  end

  def start_service_api_listener(names)
    klass = Class.new { include Rubyists::Leopard::NatsApiServer }
    klass.config.logger = SemanticLogger[:ClientIntegration]
    self.class.const_set(names[:service], klass)
    @service_classes << klass
    klass.endpoint(:events, subject: names[:subject]) do |msg|
      next Dry::Monads::Failure('bad request') if msg.data['action'] == 'fail'

      Dry::Monads::Success(status: 'good')
    end
    boot_worker(klass, names)
  end

  def start_exactly_once_jetstream_listener(names, executions)
    create_stream(names)
    @buckets << names[:bucket]
    klass = build_idempotent_js_class(names, executions)
    boot_worker(klass, names)
    wait_for_consumer(names)
  end

  def send_duplicate_calls(client, subject, msg_id)
    r1, r2 = Array.new(2) { client.call(subject, { amount: 100 }, msg_id:) }
    [r1.value!.transport, r1.value!.data[:duplicate], r2.value!.data[:duplicate]]
  end

  def build_idempotent_js_class(names, executions)
    klass = Class.new { include Rubyists::Leopard::NatsApiServer }
    register_service_class(names[:service], klass)
    klass.transport :jetstream, fetch_timeout: 0.25
    klass.use Rubyists::Leopard::IdempotencyMiddleware, bucket: names[:bucket], ttl: 60
    klass.endpoint(:events, subject: names[:subject], durable: names[:durable]) { |msg| (executions << msg.msg_id) && Dry::Monads::Success(msg.data) }
    klass
  end

  def register_service_class(name, klass)
    klass.config.logger = SemanticLogger[:ClientIntegration]
    self.class.const_set(name, klass)
    @service_classes << klass
  end

  def boot_worker(klass, names)
    worker = klass.new
    worker.setup_worker(nats_url: NATS_URL, service_opts: { name: names[:service], version: '1.0.0' })
    @workers << worker
    worker
  end

  def wait_for_consumer(names)
    Timeout.timeout(WAIT_TIMEOUT) do
      loop do
        @jetstream.consumer_info(names[:stream], names[:durable])
        return
      rescue NATS::JetStream::Error::NotFound
        sleep 0.05
      end
    end
  end

  def assert_no_more_events(queue)
    Timeout.timeout(0.6) { queue.pop }

    flunk 'expected strictly one execution'
  rescue Timeout::Error
    nil
  end
end

class ClientCutoverAndExpectationsIntegrationTest < Minitest::Test
  include ClientIntegrationHelpers

  def setup = setup_client_context
  def teardown = teardown_client_context

  def test_enforces_jetstream_expected_stream_and_sequence_preconditions
    names = build_names
    create_stream(names)
    outcomes = run_precondition_calls(new_client, names)

    assert_equal [true, true, true], outcomes
    assert_equal 1, @jetstream.stream_info(names[:stream]).state.messages
  end

  def test_zero_gap_cutover_from_service_api_to_jetstream_normalizes_without_resending
    names = build_names
    worker = start_counting_service_api(names, Queue.new)
    transports, seqs = run_service_api_to_js_cutover(new_client, worker, names)

    assert_equal %i[service_api jetstream jetstream], transports
    assert_equal [1, 2], seqs
    assert_equal 2, @jetstream.stream_info(names[:stream]).state.messages
  end

  def test_zero_gap_cutover_from_jetstream_to_service_api_normalizes_without_resending
    executions = Queue.new
    names = build_names
    create_stream(names)
    summary = run_js_to_service_api_cutover(new_client, names, executions)

    assert_equal [:jetstream, :service_api, { 'handled' => 2 }], summary
    assert_equal 2, Timeout.timeout(WAIT_TIMEOUT) { executions.pop }
    assert_empty executions
  end

  private

  def run_precondition_calls(client, names)
    wrong_stream = client.call(names[:subject], { n: 1 }, expected_stream: 'WRONG_STREAM')
    first_ok = client.call(names[:subject], { n: 1 }, expected_stream: names[:stream], expected_last_subject_sequence: 0)
    wrong_seq = client.call(names[:subject], { n: 2 }, expected_last_subject_sequence: 0)
    [wrong_stream.failure?, first_ok.success?, wrong_seq.failure?]
  end

  def run_service_api_to_js_cutover(client, worker, names)
    first = client.call(names[:subject], { step: 1 })
    switch_service_api_to_jetstream(worker, names)
    second = client.call(names[:subject], { step: 2 })
    third = client.call(names[:subject], { step: 3 })
    [[first, second, third].map { |r| r.value!.transport }, [second.value!.data[:seq], third.value!.data[:seq]]]
  end

  def run_js_to_service_api_cutover(client, names, executions)
    first = client.call(names[:subject], { step: 1 })
    switch_jetstream_to_service_api(names, executions)
    second = client.call(names[:subject], { step: 2 })
    [first.value!.transport, second.value!.transport, second.value!.data]
  end

  def switch_service_api_to_jetstream(worker, names)
    worker.stop
    @workers.delete(worker)
    create_stream(names)
  end

  def switch_jetstream_to_service_api(names, executions)
    @jetstream.delete_stream(names[:stream])
    @streams.delete(names[:stream])
    start_counting_service_api(names, executions)
  end

  def start_counting_service_api(names, executions)
    klass = build_counting_service_class(names, executions)
    worker = klass.new
    worker.setup_worker(nats_url: NATS_URL, service_opts: { name: names[:service], version: '1.0.0' })
    @workers << worker
    worker
  end

  def build_counting_service_class(names, executions)
    klass = Class.new { include Rubyists::Leopard::NatsApiServer }
    klass.config.logger = SemanticLogger[:ClientIntegration]
    self.class.const_set(names[:service], klass)
    @service_classes << klass
    klass.endpoint(:events, subject: names[:subject], &counting_handler(executions))
    klass
  end

  def counting_handler(executions)
    lambda do |msg|
      executions << msg.data['step']
      Dry::Monads::Success(handled: msg.data['step'])
    end
  end
end

class ClientDurableReplyIntegrationTest < Minitest::Test
  include ClientIntegrationHelpers

  def setup = setup_client_context
  def teardown = teardown_client_context

  def test_jetstream_durable_reply_returns_handler_result_across_multiple_buckets
    names = build_names
    start_js_reply_worker(names) { |msg| Dry::Monads::Success(charged: msg.data['amount']) }
    outcomes = call_across_two_buckets(new_client, names)

    assert_equal [[:jetstream, { 'charged' => 42 }], [:jetstream, { 'charged' => 84 }]], outcomes
  end

  def test_jetstream_durable_reply_returns_failure_on_terminal_handler_error
    names = build_names
    bucket = register_bucket("cli_reperr_#{names[:token]}")
    start_js_reply_worker(names) { |_| raise 'insufficient funds' }

    result = new_client.call(names[:subject], { amount: 999 }, reply: { bucket:, ttl: 60 })

    assert_predicate result, :failure?
    assert_equal ['500', 'insufficient funds'], [result.failure.code, result.failure.description]
  end

  def test_fetch_reply_recovers_durable_result_from_separate_client_instance
    names = build_names
    bucket = register_bucket("cli_fetch_#{names[:token]}")
    start_js_reply_worker(names) { |msg| Dry::Monads::Success(echo: msg.data['val']) }
    fetched = call_then_fetch_from_second_client(names, bucket)

    assert_equal({ 'echo' => 'persisted' }, fetched.value!.data)
  end

  def test_durable_reply_with_idempotency_replays_cached_result_to_second_client
    executions = Queue.new
    names = build_names
    bucket = register_bucket("cli_idem_rep_#{names[:token]}")
    start_idempotent_reply_worker(names, executions)
    r1, r2 = call_same_order_from_two_clients(names[:subject], bucket)

    assert_equal [{ 'charged' => 75 }, { 'charged' => 75 }], [r1.value!.data, r2.value!.data]
    assert_equal 'ord-75', Timeout.timeout(WAIT_TIMEOUT) { executions.pop }
    assert_empty executions
  end

  private

  def register_bucket(name)
    @buckets << name
    name
  end

  def call_across_two_buckets(client, names)
    b1 = register_bucket("cli_rep1_#{names[:token]}")
    b2 = register_bucket("cli_rep2_#{names[:token]}")
    [[42, b1], [84, b2]].map do |amount, bucket|
      res = client.call(names[:subject], { amount: }, reply: { bucket:, ttl: 60 }).value!
      [res.transport, res.data]
    end
  end

  def call_then_fetch_from_second_client(names, bucket)
    msg_id = "f-#{names[:token]}"
    new_client.call(names[:subject], { val: 'persisted' }, msg_id:, reply: { bucket:, ttl: 60 })
    new_client.fetch_reply(names[:subject], msg_id, bucket:)
  end

  def call_same_order_from_two_clients(subject, bucket)
    payload = { order_id: 'ord-75', amount: 75 }
    Array.new(2) { new_client.call(subject, payload, reply: { bucket:, ttl: 60 }) }
  end

  def start_js_reply_worker(names, &)
    create_stream(names)
    klass = build_js_service_class(names)
    klass.endpoint(:events, subject: names[:subject], durable: names[:durable], &)
    boot_js_worker(klass, names)
  end

  def start_idempotent_reply_worker(names, executions)
    create_stream(names)
    @buckets << names[:bucket]
    klass = build_js_service_class(names)
    klass.use(Rubyists::Leopard::IdempotencyMiddleware, bucket: names[:bucket], ttl: 60, key: ->(msg) { msg.data['order_id'] })
    klass.endpoint(:events, subject: names[:subject], durable: names[:durable], &idempotent_charge_handler(executions))
    boot_js_worker(klass, names)
  end

  def build_js_service_class(names)
    klass = Class.new { include Rubyists::Leopard::NatsApiServer }
    klass.config.logger = SemanticLogger[:ClientIntegration]
    self.class.const_set(names[:service], klass)
    @service_classes << klass
    klass.transport :jetstream, fetch_timeout: 0.25
    klass
  end

  def idempotent_charge_handler(executions)
    lambda do |msg|
      executions << msg.data['order_id']
      Dry::Monads::Success(charged: msg.data['amount'])
    end
  end

  def boot_js_worker(klass, names)
    worker = klass.new
    worker.setup_worker(nats_url: NATS_URL, service_opts: { name: names[:service], version: '1.0.0' })
    wait_for_js_consumer(names)
    @workers << worker
  end
end

class ClientDurableReplyRecoveryIntegrationTest < Minitest::Test
  include ClientIntegrationHelpers

  def setup = setup_client_context
  def teardown = teardown_client_context

  def test_explicit_msg_id_short_circuits_from_kv_without_republishing
    executions = Queue.new
    names = build_names
    bucket = register_bucket("cli_short_#{names[:token]}")
    start_js_reply_worker(names) { |msg| (executions << msg.msg_id) && Dry::Monads::Success(charged: msg.data['amount']) }
    summary = run_short_circuit_calls(names, bucket, executions)

    assert_equal [{ 'charged' => 55 }, { 'charged' => 55 }, 1, "pay-#{names[:token]}"], summary
    assert_empty executions
  end

  def test_second_client_recovers_in_flight_reply_inside_duplicate_window
    executions = Queue.new
    names = build_names
    bucket = register_bucket("cli_inflight_#{names[:token]}")
    start_slow_js_reply_worker(names, executions)
    summary = simulate_pod_death_and_retry(names, bucket, executions)

    assert_equal [:timeout, { 'job' => 'export', 'done' => true }, 1, "job-#{names[:token]}"], summary
    assert_empty executions
  end

  private

  def register_bucket(name)
    @buckets << name
    name
  end

  def run_short_circuit_calls(names, bucket, executions)
    msg_id = "pay-#{names[:token]}"
    r1, r2 = Array.new(2) { new_client.call(names[:subject], { amount: 55 }, msg_id:, reply: { bucket:, ttl: 60 }) }
    [r1.value!.data, r2.value!.data, stream_message_count(names), Timeout.timeout(WAIT_TIMEOUT) { executions.pop }]
  end

  def simulate_pod_death_and_retry(names, bucket, executions)
    msg_id = "job-#{names[:token]}"
    pod_a = new_client
    first = pod_a.call(names[:subject], { job: 'export' }, msg_id:, timeout: 0.1, reply: { bucket:, ttl: 60 })
    pod_a.close
    second = new_client.call(names[:subject], { job: 'export' }, msg_id:, timeout: 3, reply: { bucket:, ttl: 60 })
    [first.failure.code, second.value!.data, stream_message_count(names), Timeout.timeout(WAIT_TIMEOUT) { executions.pop }]
  end

  def stream_message_count(names) = @jetstream.stream_info(names[:stream]).state.messages

  def start_slow_js_reply_worker(names, executions)
    start_js_reply_worker(names) do |msg|
      executions << msg.msg_id
      sleep 0.35
      Dry::Monads::Success(job: msg.data['job'], done: true)
    end
  end

  def start_js_reply_worker(names, &)
    create_stream(names)
    klass = Class.new { include Rubyists::Leopard::NatsApiServer }
    klass.config.logger = SemanticLogger[:ClientIntegration]
    self.class.const_set(names[:service], klass)
    @service_classes << klass
    klass.transport :jetstream, fetch_timeout: 0.25
    klass.endpoint(:events, subject: names[:subject], durable: names[:durable], &)
    boot_js_worker(klass, names)
  end

  def boot_js_worker(klass, names)
    worker = klass.new
    worker.setup_worker(nats_url: NATS_URL, service_opts: { name: names[:service], version: '1.0.0' })
    wait_for_js_consumer(names)
    @workers << worker
  end
end

class ClientLiveCutoverAndStreamDedupIntegrationTest < Minitest::Test
  include ClientIntegrationHelpers

  def setup = setup_client_context
  def teardown = teardown_client_context

  def test_live_overlapping_service_api_and_jetstream_cutover_executes_once
    executions = Queue.new
    names = build_names
    @buckets << names[:bucket]
    client = warm_overlapping_cutover(names, executions)
    client.call(names[:subject], { step: 2 }, msg_id: "cut-#{names[:token]}")

    assert_equal "cut-#{names[:token]}", Timeout.timeout(WAIT_TIMEOUT) { executions.pop }
    assert_no_extra_execution(executions)
  end

  def test_first_publish_after_service_api_to_jetstream_cutover_enforces_preconditions
    names = build_names
    summary = run_cutover_precondition_sequence(new_client, names)

    assert_equal [:service_api, true, :jetstream, true, 1], summary
  end

  def test_reusing_msg_id_across_subjects_in_single_stream_fails_fast
    names = build_names
    @jetstream.add_stream(name: names[:stream], subjects: ["leopard_cli.wild.#{names[:token]}.*"])
    @streams << names[:stream]
    outcomes = run_cross_subject_dedup_calls(new_client, names)

    assert_equal [true, :duplicate_subject_mismatch, :duplicate_subject_mismatch, 1], outcomes
  end

  private

  def warm_overlapping_cutover(names, executions)
    start_overlapping_service_api(names, executions)
    client = new_client
    client.call(names[:subject], { step: 1 }, msg_id: "warm-#{names[:token]}")
    Timeout.timeout(WAIT_TIMEOUT) { executions.pop }
    start_overlapping_jetstream(names, executions)
    client
  end

  def run_cutover_precondition_sequence(client, names)
    warm = warm_and_cutover_service_api(client, names)
    rejected = client.call(names[:subject], { step: 2 }, expected_stream: 'WRONG_STREAM')
    accepted = client.call(names[:subject], { step: 3 }, expected_stream: names[:stream])
    [warm, rejected.failure?, rejected.failure.transport, accepted.success?, stream_messages(names)]
  end

  def warm_and_cutover_service_api(client, names)
    worker = start_plain_service_api(names)
    warm = client.call(names[:subject], { step: 1 }).value!.transport
    @workers.delete(worker)&.stop
    create_stream(names)
    warm
  end

  def run_cross_subject_dedup_calls(client, names)
    msg_id = "order-#{names[:token]}"
    prefix = "leopard_cli.wild.#{names[:token]}"
    @buckets << (bucket = "cli_wild_#{names[:token]}")
    first = client.call("#{prefix}.charge", { n: 1 }, msg_id:)
    second = client.call("#{prefix}.ship", { n: 2 }, msg_id:)
    with_reply = client.call("#{prefix}.ship", { n: 2 }, msg_id:, reply: { bucket:, ttl: 60 }, timeout: 2)
    [first.success?, second.failure.code, with_reply.failure.code, stream_messages(names)]
  end

  def stream_messages(names) = @jetstream.stream_info(names[:stream]).state.messages

  def start_plain_service_api(names)
    klass = build_named_class("#{names[:service]}Plain")
    klass.endpoint(:events, subject: names[:subject]) { |_| Dry::Monads::Success(ok: true) }
    boot_worker(klass, "#{names[:service]}Plain")
  end

  def start_overlapping_service_api(names, executions)
    klass = build_idempotent_class("#{names[:service]}Old", names, executions)
    boot_worker(klass, "#{names[:service]}Old")
  end

  def start_overlapping_jetstream(names, executions)
    create_stream(names)
    klass = build_idempotent_class("#{names[:service]}New", names, executions, jetstream: true)
    boot_worker(klass, "#{names[:service]}New")
    derived = Rubyists::Leopard::NatsJetstreamEndpoint.derive_durable_name(names[:subject])
    wait_for_js_consumer(stream: names[:stream], durable: derived)
  end

  def build_idempotent_class(name, names, executions, jetstream: false)
    klass = build_named_class(name)
    klass.transport :jetstream, fetch_timeout: 0.25 if jetstream
    klass.use Rubyists::Leopard::IdempotencyMiddleware, bucket: names[:bucket], ttl: 60
    klass.endpoint(:events, subject: names[:subject]) { |msg| (executions << msg.msg_id) && Dry::Monads::Success(ok: true) }
    klass
  end

  def build_named_class(name)
    klass = Class.new { include Rubyists::Leopard::NatsApiServer }
    klass.config.logger = SemanticLogger[:ClientIntegration]
    self.class.const_set(name, klass)
    @service_classes << klass
    klass
  end

  def boot_worker(klass, service_name)
    worker = klass.new
    worker.setup_worker(nats_url: NATS_URL, service_opts: { name: service_name, version: '1.0.0' })
    @workers << worker
    worker
  end

  def assert_no_extra_execution(queue)
    Timeout.timeout(0.6) { queue.pop }

    flunk 'expected strictly one execution during overlapping cutover'
  rescue Timeout::Error
    nil
  end
end

class ClientWorkQueueDedupIntegrationTest < Minitest::Test
  include ClientIntegrationHelpers

  def setup = setup_client_context
  def teardown = teardown_client_context

  def test_workqueue_multi_subject_stream_fails_closed_after_original_message_acked
    names = build_names
    prefix = "leopard_cli.wq.#{names[:token]}"
    create_workqueue_stream(names[:stream], ["#{prefix}.*"])
    outcomes = run_acked_workqueue_cross_subject(names, prefix)

    assert_equal [0, :duplicate_subject_unverified, :duplicate_subject_unverified], outcomes
  end

  def test_workqueue_single_subject_stream_allows_same_subject_duplicate_after_ack
    names = build_names
    create_workqueue_stream(names[:stream], [names[:subject]])
    duplicate = run_acked_single_subject_retry(names)

    assert_predicate duplicate, :success?
    assert duplicate.value!.data[:duplicate]
  end

  private

  def create_workqueue_stream(name, subjects)
    @jetstream.add_stream(name:, subjects:, retention: 'workqueue')
    @streams << name
  end

  def run_acked_workqueue_cross_subject(names, prefix)
    msg_id = "wq-#{names[:token]}"
    publish_and_consume_workqueue(names, "#{prefix}.charge", msg_id)
    @buckets << (bucket = "cli_wq_#{names[:token]}")
    second = new_client.call("#{prefix}.ship", { n: 2 }, msg_id:)
    with_reply = new_client.call("#{prefix}.ship", { n: 2 }, msg_id:, reply: { bucket:, ttl: 60 }, timeout: 2)
    [@jetstream.stream_info(names[:stream]).state.messages, second.failure.code, with_reply.failure.code]
  end

  def run_acked_single_subject_retry(names)
    msg_id = "wqs-#{names[:token]}"
    publish_and_consume_workqueue(names, names[:subject], msg_id)
    new_client.call(names[:subject], { n: 1 }, msg_id:)
  end

  def publish_and_consume_workqueue(names, subject, msg_id)
    done = Queue.new
    start_wq_worker(names, subject, done)
    new_client.call(subject, { n: 1 }, msg_id:)
    Timeout.timeout(WAIT_TIMEOUT) { done.pop }
    wait_for_empty_stream(names[:stream])
  end

  def start_wq_worker(names, subject, done)
    klass = Class.new { include Rubyists::Leopard::NatsApiServer }
    klass.config.logger = SemanticLogger[:ClientIntegration]
    self.class.const_set(names[:service], klass)
    @service_classes << klass
    klass.transport :jetstream, fetch_timeout: 0.25
    klass.endpoint(:events, subject:, durable: names[:durable]) { |msg| (done << msg.msg_id) && Dry::Monads::Success(ok: true) }
    boot_wq_worker(klass, names)
  end

  def boot_wq_worker(klass, names)
    worker = klass.new
    worker.setup_worker(nats_url: NATS_URL, service_opts: { name: names[:service], version: '1.0.0' })
    wait_for_js_consumer(names)
    @workers << worker
  end

  def wait_for_empty_stream(stream)
    Timeout.timeout(WAIT_TIMEOUT) do
      sleep 0.05 until @jetstream.stream_info(stream).state.messages.zero?
    end
  end
end
