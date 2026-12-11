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

  private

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

class ClientExpectationsAndStreamDedupIntegrationTest < Minitest::Test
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

  def test_reusing_msg_id_across_subjects_in_single_stream_fails_fast
    names = build_names
    @jetstream.add_stream(name: names[:stream], subjects: ["leopard_cli.wild.#{names[:token]}.*"])
    @streams << names[:stream]
    outcomes = run_cross_subject_dedup_calls(new_client, names)

    assert_equal [true, :duplicate_subject_mismatch, :duplicate_subject_mismatch, 1], outcomes
  end

  private

  def run_precondition_calls(client, names)
    wrong_stream = client.call(names[:subject], { n: 1 }, expected_stream: 'WRONG_STREAM')
    first_ok = client.call(names[:subject], { n: 1 }, expected_stream: names[:stream], expected_last_subject_sequence: 0)
    wrong_seq = client.call(names[:subject], { n: 2 }, expected_last_subject_sequence: 0)
    [wrong_stream.failure?, first_ok.success?, wrong_seq.failure?]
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
end

class ClientMigrationPatternsIntegrationTest < Minitest::Test
  include ClientIntegrationHelpers

  def setup = setup_client_context
  def teardown = teardown_client_context

  def test_versioned_migration_preserving_v1_namespace_deduplicates_cross_version_retry
    executions = Queue.new
    names = build_names
    @buckets << names[:bucket]
    summary = run_versioned_v1_to_v2_retry(names, executions)

    assert_equal [:service_api, :jetstream, "op-#{names[:token]}"], summary
    assert_no_extra_execution(executions)
  end

  def test_stop_then_start_in_place_cutover_preserves_pre_cutover_idempotency
    executions = Queue.new
    names = build_names
    @buckets << names[:bucket]
    summary = run_stop_then_start_cutover(new_client, names, executions)

    assert_equal [:service_api, :jetstream, "op-#{names[:token]}"], summary
    assert_no_extra_execution(executions)
  end

  private

  def run_stop_then_start_cutover(client, names, executions)
    msg_id = "op-#{names[:token]}"
    before = run_pre_cutover_service_api(client, names, executions, msg_id)
    boot_in_place_jetstream(names, executions)
    client.clear_transport_cache!
    after = client.call(names[:subject], { step: 1 }, msg_id:).value!.transport
    [before, after, Timeout.timeout(WAIT_TIMEOUT) { executions.pop }]
  end

  def run_pre_cutover_service_api(client, names, executions, msg_id)
    worker = start_migration_worker("#{names[:service]}V1", names, executions, subject: names[:subject])
    transport = client.call(names[:subject], { step: 1 }, msg_id:).value!.transport
    @workers.delete(worker)&.stop
    transport
  end

  def boot_in_place_jetstream(names, executions)
    create_stream(names)
    start_migration_worker("#{names[:service]}V2", names, executions, subject: names[:subject], namespace: names[:subject], jetstream: true)
    wait_for_js_consumer(names)
  end

  def run_versioned_v1_to_v2_retry(names, executions)
    v1_sub = "#{names[:subject]}.v1"
    v2_sub = "#{names[:subject]}.v2"
    start_versioned_listeners(names, executions, v1_sub, v2_sub)
    msg_id = "op-#{names[:token]}"
    r1 = new_client.call(v1_sub, { step: 1 }, msg_id:)
    r2 = new_client.call(v2_sub, { step: 1 }, msg_id:)
    [r1.value!.transport, r2.value!.transport, Timeout.timeout(WAIT_TIMEOUT) { executions.pop }]
  end

  def start_versioned_listeners(names, executions, v1_sub, v2_sub)
    start_migration_worker("#{names[:service]}Old", names, executions, subject: v1_sub)
    @jetstream.add_stream(name: names[:stream], subjects: [v2_sub])
    @streams << names[:stream]
    start_migration_worker("#{names[:service]}New", names, executions, subject: v2_sub, namespace: v1_sub, jetstream: true)
    wait_for_js_consumer(names)
  end

  def start_migration_worker(service_name, names, executions, **)
    klass = build_migration_class(service_name, names, executions, **)
    worker = klass.new
    worker.setup_worker(nats_url: NATS_URL, service_opts: { name: service_name, version: '1.0.0' })
    @workers << worker
    worker
  end

  def build_migration_class(service_name, names, executions, **opts)
    klass = register_integration_service(service_name)
    klass.transport :jetstream, fetch_timeout: 0.25 if opts[:jetstream]
    idem_opts = { bucket: names[:bucket], ttl: 60, **(opts[:namespace] ? { namespace: opts[:namespace] } : {}) }
    klass.use Rubyists::Leopard::IdempotencyMiddleware, **idem_opts
    ep_opts = opts[:jetstream] ? { subject: opts[:subject], durable: names[:durable] } : { subject: opts[:subject] }
    klass.endpoint(:events, **ep_opts) { |msg| (executions << msg.msg_id) && Dry::Monads::Success(ok: true) }
    klass
  end

  def register_integration_service(service_name)
    klass = Class.new { include Rubyists::Leopard::NatsApiServer }
    klass.config.logger = SemanticLogger[:ClientIntegration]
    self.class.const_set(service_name, klass)
    @service_classes << klass
    klass
  end

  def assert_no_extra_execution(queue)
    Timeout.timeout(0.6) { queue.pop }

    flunk 'expected strictly one execution across cutover retry'
  rescue Timeout::Error
    nil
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

class ClientMiddlewareContractIntegrationTest < Minitest::Test
  include ClientIntegrationHelpers

  def setup = setup_client_context
  def teardown = teardown_client_context

  def test_lowercase_nats_msg_id_rewrite_via_middleware_preserves_jetstream_dedup
    names = build_names
    create_stream(names)
    summary = run_rewritten_dedup_publishes(names)

    assert_equal [false, true, 1], summary
  end

  def test_codec_reject_returns_400_with_description_on_service_api_and_terms_with_reply_on_jetstream
    svc_res, js_res, js_attempts = run_codec_rejection_checks

    assert_equal ['400', 'malformed frame'], [svc_res.failure.code, svc_res.failure.description]
    assert_equal ['400', 'malformed frame', 1], [js_res.failure.code, js_res.failure.description, js_attempts]
  end

  private

  def run_rewritten_dedup_publishes(names)
    client = new_client { |c| c.use lowercase_msg_id_middleware }
    msg_id = "dedup-#{names[:token]}"
    r1, r2 = Array.new(2) { client.call(names[:subject], { n: 1 }, msg_id:).value!.data[:duplicate] }
    [r1, r2, @jetstream.stream_info(names[:stream]).state.messages]
  end

  def run_codec_rejection_checks
    svc_res = run_service_api_codec_rejection(build_names)
    js_res, js_attempts = run_jetstream_codec_rejection(build_names)
    [svc_res, js_res, js_attempts]
  end

  def run_service_api_codec_rejection(names)
    klass = build_rejecting_service(names, Queue.new)
    boot_rejecting_worker(klass, names[:service])
    new_client.call(names[:subject], 'BAD')
  end

  def run_jetstream_codec_rejection(names)
    attempts = Queue.new
    create_stream(names)
    @buckets << (bucket = "cli_rej_#{names[:token]}")
    boot_rejecting_worker(build_rejecting_service(names, attempts, jetstream: true), names[:service])
    wait_for_js_consumer(names)
    res = new_client.call(names[:subject], 'BAD', reply: { bucket:, ttl: 60 }, timeout: 2)
    [res, drain_attempt_count(attempts)]
  end

  def build_rejecting_service(names, queue, jetstream: false)
    klass = register_rejecting_class(names[:service])
    klass.transport :jetstream, fetch_timeout: 0.25 if jetstream
    klass.use(rejecting_codec_middleware, attempts: queue)
    opts = jetstream ? { subject: names[:subject], durable: names[:durable] } : { subject: names[:subject] }
    klass.endpoint(:events, **opts) { |_| Dry::Monads::Success(ok: true) }
    klass
  end

  def register_rejecting_class(service_name)
    klass = Class.new { include Rubyists::Leopard::NatsApiServer }
    klass.config.logger = SemanticLogger[:ClientIntegration]
    self.class.const_set(service_name, klass)
    @service_classes << klass
    klass
  end

  def boot_rejecting_worker(klass, service_name)
    worker = klass.new
    worker.setup_worker(nats_url: NATS_URL, service_opts: { name: service_name, version: '1.0.0' })
    @workers << worker
  end

  def drain_attempt_count(queue)
    first = Timeout.timeout(WAIT_TIMEOUT) { queue.pop }
    count = first ? 1 : 0
    begin
      Timeout.timeout(0.4) { queue.pop } && (count += 1)
    rescue Timeout::Error
      count
    end
  end

  def lowercase_msg_id_middleware
    Class.new(Rubyists::Leopard::Middleware) do
      def call(req)
        set_header(req, 'nats-msg-id', header(req, 'Nats-Msg-Id'))
        @app.call(req)
      end
    end
  end

  def rejecting_codec_middleware
    Class.new(Rubyists::Leopard::CodecMiddleware) do
      def call(_wrapper)
        options[:attempts] << :seen
        reject('malformed frame')
      end
    end
  end
end

class ClientTypedCodecReplayIntegrationTest < Minitest::Test
  include ClientIntegrationHelpers

  def setup = setup_client_context
  def teardown = teardown_client_context

  def test_idempotency_outside_codec_replays_cached_response_schema_header_and_bytes
    executions = Queue.new
    names = build_names
    @buckets << names[:bucket]
    first, second = run_typed_codec_replay_calls(names, executions)
    expected = [{ 'Content-Type' => 'application/x-protobuf', 'Leopard-Protobuf-Class' => 'example.Timestamp' }, "\x08\x96\x01".b]

    assert_equal [expected, expected], [first, second]
    assert_equal [:ran, true], [Timeout.timeout(WAIT_TIMEOUT) { executions.pop }, executions.empty?]
  end

  def test_jetstream_durable_reply_propagates_codec_declared_headers_through_use_stack
    names = build_names
    reply_bucket = "rep_#{names[:token]}"
    @buckets.push(names[:bucket], reply_bucket)
    res = run_jetstream_declared_header_call(names, reply_bucket)

    assert_equal ['OrderV3', "\x08\x96\x01".b, nil, nil],
      [res.headers['X-Custom-Schema'], res.data.b, res.headers['Authorization'], res.headers['Leopard-Tenant']]
  end

  private

  def run_jetstream_declared_header_call(names, reply_bucket)
    create_stream(names)
    boot_jetstream_declared_header_worker(names, reply_bucket)
    hdrs = { 'Authorization' => 'Bearer ALICE', 'Leopard-Tenant' => 'tenant-A' }
    new_client.call(names[:subject], "\x01".b, headers: hdrs, msg_id: "js-#{names[:token]}", reply: true, reply_bucket:).value!
  end

  def boot_jetstream_declared_header_worker(names, reply_bucket)
    klass = register_typed_class(names[:service])
    klass.transport :jetstream
    klass.use Rubyists::Leopard::IdempotencyMiddleware, bucket: names[:bucket], ttl: 60
    klass.use duck_typed_custom_header_codec
    klass.endpoint(:events, subject: names[:subject], durable: names[:durable], reply_bucket:) { |_| Dry::Monads::Success("\x08\x96\x01".b) }
    worker = klass.new
    worker.setup_worker(nats_url: NATS_URL)
    @workers << worker
  end

  def duck_typed_custom_header_codec
    Class.new do
      def self.codec? = true
      def self.response_headers = %w[X-Custom-Schema]
      def initialize(app) = (@app = app)

      def call(wrapper)
        @app.call(wrapper).fmap { |b| wrapper.reply_headers.merge!('X-Custom-Schema' => 'OrderV3', 'Leopard-Tenant' => 'leaked') && b }
      end
    end
  end

  def run_typed_codec_replay_calls(names, executions)
    boot_typed_replay_worker(names, executions)
    client = new_client
    [['Bearer ALICE', 't1'], ['Bearer BOB', 't2']].map { |auth, trace| call_typed_replay(client, names, auth, trace) }
  end

  def call_typed_replay(client, names, auth, trace)
    hdrs = { 'Content-Type' => 'application/x-protobuf', 'Leopard-Protobuf-Class' => 'example.Duration',
             'Authorization' => auth, 'traceparent' => trace }
    res = client.call(names[:subject], "\x01".b, headers: hdrs, msg_id: "rep-#{names[:token]}").value!
    [res.headers, res.data.b]
  end

  def boot_typed_replay_worker(names, executions)
    klass = build_typed_replay_class(names, executions)
    worker = klass.new
    worker.setup_worker(nats_url: NATS_URL, service_opts: { name: names[:service], version: '1.0.0' })
    @workers << worker
  end

  def build_typed_replay_class(names, executions)
    klass = register_typed_class(names[:service])
    klass.use Rubyists::Leopard::IdempotencyMiddleware, bucket: names[:bucket], ttl: 60
    klass.use typed_schema_codec_middleware
    klass.endpoint(:events, subject: names[:subject]) { |_| (executions << :ran) && Dry::Monads::Success("\x08\x96\x01".b) }
    klass
  end

  def register_typed_class(service_name)
    klass = Class.new { include Rubyists::Leopard::NatsApiServer }
    klass.config.logger = SemanticLogger[:ClientIntegration]
    self.class.const_set(service_name, klass)
    @service_classes << klass
    klass
  end

  def typed_schema_codec_middleware
    Class.new(Rubyists::Leopard::CodecMiddleware) do
      def self.response_headers = %w[Leopard-Protobuf-Class]

      def call(wrapper)
        @app.call(wrapper).fmap do |bytes|
          set_content_type(wrapper, 'application/x-protobuf')
          set_header(wrapper, 'Leopard-Protobuf-Class', 'example.Timestamp')
          bytes
        end
      end
    end
  end
end

class ClientReplyHeaderIsolationIntegrationTest < Minitest::Test
  include ClientIntegrationHelpers

  REQUEST_HEADERS = {
    'Content-Type' => 'application/x-protobuf', 'Leopard-Protobuf-Class' => 'example.Request',
    'Authorization' => 'Bearer request-token', 'traceparent' => 'request-trace',
    'Nats-Service-Error' => 'request header', 'Nats-Service-Error-Code' => '400'
  }.freeze
  BODY = "\x08\x96\x01".b.freeze

  def setup = setup_client_context
  def teardown = teardown_client_context

  def test_service_api_reply_does_not_echo_request_headers_or_report_a_service_error
    names = build_names
    boot_raw_reply_worker(names, :service_api)

    result = new_client.call(names[:subject], BODY, headers: REQUEST_HEADERS).value!

    assert_equal [BODY, {}], [result.data, result.headers]
  end

  def test_jetstream_reply_envelope_does_not_store_request_headers
    names = build_names
    create_stream(names)
    @buckets << names[:bucket]
    boot_raw_reply_worker(names, :jetstream)
    result = new_client.call(names[:subject], BODY, headers: REQUEST_HEADERS, msg_id: 'raw-1', reply: { bucket: names[:bucket] })
    envelope = stored_reply(names, 'raw-1')

    assert_equal [BODY, {}, {}], [result.value!.data, result.value!.headers, envelope['headers']]
  end

  private

  def boot_raw_reply_worker(names, transport)
    klass = Class.new { include Rubyists::Leopard::NatsApiServer }
    klass.transport transport
    klass.endpoint(:raw, subject: names[:subject], durable: names[:durable]) { |_| Dry::Monads::Success(BODY) }
    self.class.const_set(names[:service], klass)
    @service_classes << klass
    worker = klass.new
    worker.setup_worker(nats_url: NATS_URL)
    @workers << worker
  end

  def stored_reply(names, msg_id)
    key = Rubyists::Leopard::Client::ReplyCodec.reply_key_for(names[:subject], msg_id)
    JSON.parse(@jetstream.key_value(names[:bucket]).get(key).value)
  end
end

class ClientJsonMiddlewareIntegrationTest < Minitest::Test
  include ClientIntegrationHelpers

  def setup
    setup_client_context
    Rubyists::Leopard::JsonMiddleware.reset_deprecation_warnings!
  end

  def teardown
    Rubyists::Leopard::JsonMiddleware.reset_deprecation_warnings!
    teardown_client_context
  end

  def test_explicit_json_middleware_works_end_to_end_on_service_api_and_jetstream_with_fetch_reply
    names = build_names
    reply_bucket = "jrep_#{names[:token]}"
    @buckets << reply_bucket
    svc_res, js_res, fetched = run_explicit_json_roundtrips(names, reply_bucket)

    assert_equal [{ 'echo' => 'svc' }, { 'echo' => 'js' }, { 'echo' => 'js' }],
      [svc_res.value!.data, js_res.value!.data, fetched.value!.data]
  end

  def test_strict_json_middleware_rejects_malformed_json_with_400_on_service_api
    names = build_names
    boot_json_worker(names, strict: true)
    res = new_client(transport: :service_api).use(Rubyists::Leopard::JsonMiddleware).call(names[:subject], '{bad')

    assert_predicate res, :failure?
    assert_equal '400', res.failure.code
  end

  private

  def run_explicit_json_roundtrips(names, reply_bucket)
    boot_json_worker(names)
    svc_res = new_client(transport: :service_api).use(Rubyists::Leopard::JsonMiddleware).call(names[:subject], { val: 'svc' })
    js_names = build_names
    create_stream(js_names)
    boot_json_js_worker(js_names, reply_bucket)
    js_client = new_client(transport: :jetstream).use(Rubyists::Leopard::JsonMiddleware)
    js_res = js_client.call(js_names[:subject], { val: 'js' }, msg_id: "jm-#{js_names[:token]}", reply: { bucket: reply_bucket })
    [svc_res, js_res, js_client.fetch_reply(js_names[:subject], "jm-#{js_names[:token]}", bucket: reply_bucket)]
  end

  def boot_json_worker(names, strict: false)
    klass = build_json_service_class(names[:service], strict:)
    klass.endpoint(:echo, subject: names[:subject]) { |msg| Dry::Monads::Success(echo: msg.data['val']) }
    worker = klass.new
    worker.setup_worker(nats_url: NATS_URL, service_opts: { name: names[:service], version: '1.0.0' })
    @workers << worker
  end

  def boot_json_js_worker(names, reply_bucket)
    klass = build_json_service_class(names[:service])
    klass.transport :jetstream
    klass.endpoint(:echo, subject: names[:subject], durable: names[:durable], reply_bucket:) { |m| Dry::Monads::Success(echo: m.data['val']) }
    worker = klass.new
    worker.setup_worker(nats_url: NATS_URL)
    @workers << worker
  end

  def build_json_service_class(service_name, strict: false)
    klass = Class.new { include Rubyists::Leopard::NatsApiServer }
    klass.config.logger = SemanticLogger[:ClientIntegration]
    klass.use(Rubyists::Leopard::JsonMiddleware, strict:)
    self.class.const_set(service_name, klass)
    @service_classes << klass
    klass
  end
end
