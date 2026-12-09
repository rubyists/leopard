# frozen_string_literal: true

require 'json'
require 'open3'
require 'rbconfig'
require_relative '../helper'
require Rubyists::Leopard.libroot / 'leopard/client'

class BinaryCodecMiddleware
  def initialize(app, prefix:)
    @app = app
    @prefix = prefix
  end

  def call(request)
    request.payload = "#{@prefix}#{JSON.generate(request.payload)}"
    request.headers['Content-Type'] = 'application/x-protobuf'
    result = @app.call(request)
    return result unless result.success? && result.value!.raw.respond_to?(:data)

    Dry::Monads::Success(result.value!.with(data: { decoded: result.value!.raw.data }))
  end
end

class LeopardClientTest < Minitest::Test
  def setup
    @logger = Object.new
    @logger.define_singleton_method(:info) { |*, **| nil }
    @logger.define_singleton_method(:warn) { |*, **| nil }
    @logger.define_singleton_method(:error) { |*, **| nil }
  end

  def test_validates_transport_mode
    assert_raises(Rubyists::Leopard::ConfigurationError) { Rubyists::Leopard::Client.new(client: Object.new, transport: :kafka) }
  end

  def test_service_api_success_returns_response_and_reuses_msg_id_on_retries
    seen_headers = []
    nc = build_retrying_request_client(seen_headers)
    client = Rubyists::Leopard::Client.new(client: nc, transport: :service_api, retries: 1, retry_delay: 0, logger: @logger)

    result = client.call(:echo, { hello: 'world' })

    assert_predicate result, :success?
    assert_equal [{ 'ok' => true }, :service_api, seen_headers.first['Nats-Msg-Id']],
      [result.value!.data, result.value!.transport, seen_headers.last['Nats-Msg-Id']]
  end

  def test_service_api_error_headers_return_failure_error_response
    reply = Struct.new(:data, :header).new('{"field":"amount"}', { 'Nats-Service-Error' => 'invalid', 'Nats-Service-Error-Code' => '422' })
    nc = Object.new
    nc.define_singleton_method(:request) { |*, **| reply }
    client = Rubyists::Leopard::Client.new(client: nc, transport: :service_api, logger: @logger)

    result = client.call(:charge, { amount: -1 })

    assert_predicate result, :failure?
    assert_equal ['422', 'invalid', { 'field' => 'amount' }], [result.failure.code, result.failure.description, result.failure.data]
  end

  def test_jetstream_publish_returns_success_response_with_pub_ack
    ack = NATS::JetStream::PubAck.new(stream: 'ORDERS', seq: 11, duplicate: false)
    js = Object.new
    js.define_singleton_method(:publish) { |*, **| ack }
    nc = Struct.new(:jetstream).new(js)
    client = Rubyists::Leopard::Client.new(client: nc, transport: :jetstream, logger: @logger)

    result = client.call('orders.created', { id: 1 }, msg_id: 'ord-1')

    assert_predicate result, :success?
    assert_equal({ stream: 'ORDERS', seq: 11, duplicate: false, msg_id: 'ord-1' }, result.value!.data)
  end

  def test_client_middleware_transforms_outbound_payload_and_inbound_response
    sent = {}
    nc = build_binary_echo_client(sent)
    client = Rubyists::Leopard::Client.new(client: nc, transport: :service_api, logger: @logger) do |cfg|
      cfg.use BinaryCodecMiddleware, prefix: 'PROTO:'
    end

    result = client.call(:decode, { v: 1 })

    assert_equal ['PROTO:{"v":1}', 'application/x-protobuf'], [sent[:payload], sent[:headers]['Content-Type']]
    assert_equal({ decoded: 'PROTO:{"v":1}' }, result.value!.data)
  end

  def test_with_prefix_and_borrowed_connection_close_safety
    closed = false
    nc = Object.new
    nc.define_singleton_method(:closed?) { closed }
    nc.define_singleton_method(:close) { closed = true }
    client = Rubyists::Leopard::Client.new(client: nc, prefix: 'billing', logger: @logger)
    scoped = client.with_prefix(:charges)

    assert_equal 'billing.charges', scoped.prefix
    scoped.close
    client.close

    refute closed
  end

  private

  def build_retrying_request_client(seen_headers)
    attempts = 0
    nc = Object.new
    nc.define_singleton_method(:request) do |_sub, _data, header:, timeout:|
      _ = timeout
      seen_headers << header.dup
      attempts += 1
      raise NATS::Timeout, 'timed out' if attempts == 1

      Struct.new(:data, :header).new('{"ok":true}', {})
    end
    nc
  end

  def build_binary_echo_client(sent)
    nc = Object.new
    nc.define_singleton_method(:request) do |_sub, payload, header:, timeout:|
      _ = timeout
      sent[:payload] = payload
      sent[:headers] = header.dup
      Struct.new(:data, :header).new(payload, { 'Content-Type' => 'application/x-protobuf' })
    end
    nc
  end
end

class LeopardClientResilienceTest < Minitest::Test
  def setup
    @logger = Object.new
    @logger.define_singleton_method(:info) { |*, **| nil }
    @logger.define_singleton_method(:warn) { |*, **| nil }
    @logger.define_singleton_method(:error) { |*, **| nil }
  end

  def test_standalone_require_leopard_client_succeeds_in_fresh_process
    output, status = Open3.capture2(RbConfig.ruby, '-Ilib', '-rleopard/client', '-e', 'print Rubyists::Leopard::Client')

    assert_predicate status, :success?
    assert_equal 'Rubyists::Leopard::Client', output
  end

  def test_translates_expected_jetstream_options_to_nats_headers
    captured = {}
    client = build_header_capturing_js_client(captured)
    opts = { expected_stream: 'ORDERS', expected_last_msg_id: 'prev-1', expected_last_subject_sequence: 7 }

    result = client.call('orders.created', { id: 1 }, **opts)

    assert_predicate result, :success?
    assert_equal({ 'Nats-Expected-Stream' => 'ORDERS', 'Nats-Expected-Last-Msg-Id' => 'prev-1',
                   'Nats-Expected-Last-Subject-Sequence' => '7' }, captured[:header].slice(*expected_header_names))
    assert_empty captured[:extra]
  end

  def test_initial_resolution_timeout_retries_returns_failure_and_leaves_subject_uncached
    probes = 0
    js = Object.new
    js.define_singleton_method(:find_stream_name_by_subject) { |_| (probes += 1) && raise(NATS::Timeout, 'probe timeout') }
    client = Rubyists::Leopard::Client.new(client: Struct.new(:jetstream).new(js), retries: 1, retry_delay: 0, logger: @logger)

    result = client.call('orders.created', { id: 1 })
    client.call('orders.created', { id: 1 })

    assert_predicate result, :failure?
    assert_equal [:timeout, 4], [result.failure.code, probes]
  end

  def test_pre_publish_kv_failure_returns_failure_and_never_publishes
    published = false
    kv = Object.new.tap { |k| k.define_singleton_method(:get) { |_| raise NATS::IO::NoRespondersError, 'kv down' } }
    js = Object.new
    js.define_singleton_method(:key_value) { |_| kv }
    js.define_singleton_method(:publish) { |*, **| (published = true) && raise('must not publish') }
    client = Rubyists::Leopard::Client.new(client: Struct.new(:jetstream).new(js), transport: :jetstream, logger: @logger)

    result = client.call('orders.charge', { amount: 10 }, msg_id: 'ord-1', reply: true)

    assert_equal [false, :transport_error], [published, result.failure.code]
  end

  def test_auto_probe_no_responders_retries_and_returns_transport_error
    probes = 0
    js = Object.new
    js.define_singleton_method(:find_stream_name_by_subject) { |_| (probes += 1) && raise(NATS::IO::NoRespondersError, 'js down') }
    client = Rubyists::Leopard::Client.new(client: Struct.new(:jetstream).new(js), retries: 1, retry_delay: 0, logger: @logger)

    result = client.call('orders.created', { id: 1 })

    assert_equal [:transport_error, 2], [result.failure.code, probes]
  end

  private

  def expected_header_names
    %w[Nats-Expected-Stream Nats-Expected-Last-Msg-Id Nats-Expected-Last-Subject-Sequence]
  end

  def build_header_capturing_js_client(captured)
    js = Object.new
    js.define_singleton_method(:publish) do |_sub, _data, header:, timeout:, **extra|
      _ = timeout
      captured[:header] = header
      captured[:extra] = extra
      NATS::JetStream::PubAck.new(stream: 'ORDERS', seq: 1, duplicate: false)
    end
    Rubyists::Leopard::Client.new(client: Struct.new(:jetstream).new(js), transport: :jetstream, logger: @logger)
  end
end

class LeopardClientDedupAndKvResilienceTest < Minitest::Test
  def setup
    @logger = Object.new
    @logger.define_singleton_method(:info) { |*, **| nil }
    @logger.define_singleton_method(:warn) { |*, **| nil }
    @logger.define_singleton_method(:error) { |*, **| nil }
  end

  def test_auto_jetstream_publishes_directly_via_jetstream_client
    ack = NATS::JetStream::PubAck.new(stream: 'ORDERS', seq: 7, duplicate: false)
    js = Object.new
    js.define_singleton_method(:find_stream_name_by_subject) { |_| 'ORDERS' }
    js.define_singleton_method(:publish) { |*, **| ack }
    client = Rubyists::Leopard::Client.new(client: Struct.new(:jetstream).new(js), transport: :auto, logger: @logger)

    result = client.call('orders.created', { id: 7 }, msg_id: 'ord-7')

    assert_equal [:jetstream, 7], [result.value!.transport, result.value!.data[:seq]]
  end

  def test_duplicate_pub_ack_for_different_subject_fails_fast_with_duplicate_subject_mismatch
    ack = NATS::JetStream::PubAck.new(stream: 'ORDERS', seq: 1, duplicate: true)
    js = Object.new
    js.define_singleton_method(:publish) { |*, **| ack }
    js.define_singleton_method(:get_msg) { |*, **| Struct.new(:subject).new('orders.charge') }
    client = Rubyists::Leopard::Client.new(client: Struct.new(:jetstream).new(js), transport: :jetstream, logger: @logger)

    result = client.call('orders.ship', { id: 42 }, msg_id: 'order-42')

    assert_predicate result, :failure?
    assert_equal :duplicate_subject_mismatch, result.failure.code
  end

  def test_deleted_duplicate_fails_closed_on_multi_subject_stream_and_succeeds_on_single_subject_stream
    multi = build_deleted_dup_client(['orders.*']).call('orders.ship', { id: 42 }, msg_id: 'order-42')
    single = build_deleted_dup_client(['orders.ship']).call('orders.ship', { id: 42 }, msg_id: 'order-42')

    assert_equal [true, :duplicate_subject_unverified, true, true],
      [multi.failure?, multi.failure.code, single.success?, single.value!.data[:duplicate]]
  end

  def test_auto_mode_pre_publish_kv_no_responders_never_publishes_or_reprobes
    sent = false
    probes = 0
    client = build_auto_kv_failure_client(-> { probes += 1 }, -> { sent = true })

    result = client.call('orders.charge', { amount: 10 }, msg_id: 'ord-1', reply: true)

    assert_equal [false, 1, :transport_error], [sent, probes, result.failure.code]
  end

  private

  def build_auto_kv_failure_client(on_probe, on_send)
    js = build_auto_kv_failure_js(on_probe, on_send)
    nc = Object.new
    nc.define_singleton_method(:jetstream) { js }
    nc.define_singleton_method(:request) { |*, **| on_send.call && raise('must not request') }
    Rubyists::Leopard::Client.new(client: nc, transport: :auto, logger: @logger)
  end

  def build_auto_kv_failure_js(on_probe, on_send)
    kv = Object.new.tap { |k| k.define_singleton_method(:get) { |_| raise NATS::IO::NoRespondersError, 'kv down' } }
    Object.new.tap do |js|
      js.define_singleton_method(:find_stream_name_by_subject) { |_| on_probe.call == 1 ? 'ORDERS' : raise(NATS::JetStream::Error::NotFound) }
      js.define_singleton_method(:key_value) { |_| kv }
      js.define_singleton_method(:publish) { |*, **| on_send.call && raise('must not publish') }
    end
  end

  def build_deleted_dup_client(subjects)
    ack = NATS::JetStream::PubAck.new(stream: 'ORDERS', seq: 1, duplicate: true)
    cfg = Struct.new(:subjects, :sources, :mirror).new(subjects, nil, nil)
    js = Object.new
    js.define_singleton_method(:publish) { |*, **| ack }
    js.define_singleton_method(:get_msg) { |*, **| raise NATS::JetStream::Error::NotFound }
    js.define_singleton_method(:stream_info) { |_| Struct.new(:config).new(cfg) }
    Rubyists::Leopard::Client.new(client: Struct.new(:jetstream).new(js), transport: :jetstream, logger: @logger)
  end
end
