# frozen_string_literal: true

require 'json'
require_relative '../helper'
require Rubyists::Leopard.libroot / 'leopard/message_wrapper'
require Rubyists::Leopard.libroot / 'leopard/nats_jetstream_reply_store'

class NatsJetstreamReplyStoreTest < Minitest::Test
  def setup
    @puts = []
    @notifies = []
    @warnings = []
    @buckets = {}
    @jetstream = build_fake_jetstream
    @logger = Object.new.tap { |l| l.define_singleton_method(:warn) { |*a, **kw| @warnings_ref << [a, kw] } }
    @logger.instance_variable_set(:@warnings_ref, @warnings)
    @store = Rubyists::Leopard::NatsJetstreamReplyStore.new(jetstream: @jetstream, logger: @logger)
  end

  def test_skips_kv_write_when_reply_key_header_is_absent
    wrapper = build_wrapper('Nats-Msg-Id' => 'msg-1')

    assert_nil @store.write_success(wrapper, { ok: true })
    assert_empty @puts
  end

  def test_writes_success_envelope_with_allowlisted_headers_and_publishes_notification
    @store.write_success(build_wrapper(mixed_request_headers, { 'Content-Type' => 'application/json' }), { charged: 50 })
    bucket, key, payload = @puts.first
    expected_headers = { 'Content-Type' => 'application/json' }

    assert_equal %w[custom_replies billing.charge.msg-1], [bucket, key]
    assert_equal({ 'status' => 'ok', 'data' => { 'charged' => 50 }, 'headers' => expected_headers }, JSON.parse(payload))
    assert_equal [['_INBOX.leopard.c1.t1', payload]], @notifies
  end

  def test_writes_failure_envelope_from_hash_and_string
    wrapper = build_wrapper('Leopard-Reply-Key' => 'cli1.msg-2')
    @store.write_failure(wrapper, { code: 422, description: 'bad amount', data: { field: 'amount' } })
    @store.write_failure(wrapper, 'retry exhausted')

    first = JSON.parse(@puts[0][2])
    second = JSON.parse(@puts[1][2])

    assert_equal ['error', '422', 'bad amount', { 'field' => 'amount' }], first.values_at('status', 'code', 'description', 'data')
    assert_equal %w[error 500], second.values_at('status', 'code')
  end

  def test_terminal_failure_envelope_omits_terminal_flag_and_avoids_duplicating_code_or_description
    wrapper = build_wrapper('Leopard-Reply-Key' => 'cli1.msg-term')
    @store.write_failure(wrapper, { code: '400', error: 'missing idempotency key', terminal: true })
    @store.write_failure(wrapper, { 'code' => '400', 'description' => 'bad frame', 'terminal' => true })

    first, second = @puts.map { |entry| JSON.parse(entry[2]) }

    assert_equal ['error', '400', 'missing idempotency key', nil], first.values_at('status', 'code', 'description', 'data')
    assert_equal ['error', '400', 'bad frame', nil], second.values_at('status', 'code', 'description', 'data')
    refute first.key?('terminal') || second.key?('terminal')
  end

  def test_ignores_invalid_bucket_or_key_with_warning
    @store.write_success(build_wrapper('Leopard-Reply-Key' => '.bad', 'Leopard-Reply-Bucket' => 'leopard_replies'), :ok)
    @store.write_success(build_wrapper('Leopard-Reply-Key' => 'cli1.ok', 'Leopard-Reply-Bucket' => 'bad.bucket'), :ok)

    assert_empty @puts
    assert_equal 2, @warnings.size
  end

  def test_round_trips_binary_ascii_8bit_payloads_via_base64_envelope
    require Rubyists::Leopard.libroot / 'leopard/client/reply_codec'
    binary = "\x08\x96\x01\xFF\x00".b
    wrapper = build_wrapper({ 'Leopard-Reply-Key' => 'orders.bin.m1' }, { 'Content-Type' => 'application/x-protobuf' })
    @store.write_success(wrapper, binary)
    res = Rubyists::Leopard::Client::ReplyCodec.decode_payload(@puts.first[2], subject: 'orders.bin', msg_id: 'm1', raw: nil).value!

    assert_equal [binary, Encoding::ASCII_8BIT, 'application/x-protobuf'],
      [res.data, res.data.encoding, res.headers['Content-Type']]
  end

  def test_strips_lowercase_internal_and_non_allowlisted_headers_from_durable_reply_envelope
    store = Rubyists::Leopard::NatsJetstreamReplyStore.new(
      jetstream: @jetstream, logger: @logger, extra_response_headers: %w[Leopard-Protobuf-Class],
    )
    store.write_success(build_wrapper({ 'leopard-reply-key' => 'billing.charge.msg-2' }, lowercase_and_custom_headers), { ok: true })
    expected = { 'content-type' => 'application/x-protobuf', 'leopard-protobuf-class' => 'example.Event' }

    assert_equal expected, JSON.parse(@puts.first[2])['headers']
  end

  private

  def lowercase_and_custom_headers
    {
      'leopard-reply-key' => 'billing.charge.msg-2', 'leopard-reply-bucket' => 'custom_replies',
      'leopard-notify-subject' => '_INBOX.leopard.c2.t2', 'nats-msg-id' => 'm2',
      'authorization' => 'Bearer SECRET', 'set-cookie' => 's=1', 'Leopard-Tenant' => 'acme',
      'content-type' => 'application/x-protobuf', 'leopard-proto-type' => 'example.Obsolete', 'leopard-protobuf-class' => 'example.Event'
    }
  end

  def mixed_request_headers
    {
      'Leopard-Reply-Key' => 'billing.charge.msg-1', 'Leopard-Reply-Bucket' => 'custom_replies',
      'Leopard-Notify-Subject' => '_INBOX.leopard.c1.t1', 'Nats-Msg-Id' => 'm1',
      'Authorization' => 'Bearer ALICE', 'traceparent' => 't1', 'X-Trace' => 'abc',
      'Content-Type' => 'application/x-protobuf', 'Content-Encoding' => 'gzip', 'Leopard-Protobuf-Class' => 'example.Timestamp'
    }
  end

  def build_wrapper(headers, reply_headers = {})
    Rubyists::Leopard::MessageWrapper.new(Struct.new(:data, :header).new('{}', headers)).tap do |wrapper|
      wrapper.reply_headers.merge!(reply_headers)
    end
  end

  def build_fake_jetstream
    puts_ref = @puts
    notifies_ref = @notifies
    buckets_ref = @buckets
    kv_maker = method(:build_fake_kv)
    nc = Object.new.tap { |c| c.define_singleton_method(:publish) { |sub, data| notifies_ref << [sub, data] } }
    Object.new.tap do |js|
      js.define_singleton_method(:nc) { nc }
      js.define_singleton_method(:key_value) { |name| buckets_ref[name] ||= kv_maker.call(name, puts_ref) }
    end
  end

  def build_fake_kv(name, puts_ref)
    Object.new.tap { |kv| kv.define_singleton_method(:put) { |key, value| (puts_ref << [name, key, value]) && puts_ref.size } }
  end
end
