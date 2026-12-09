# frozen_string_literal: true

require 'json'
require 'nats/client'
require_relative '../../helper'
require Rubyists::Leopard.libroot / 'leopard/client/reply_watcher'

module ReplyWatcherTestHelpers
  FakeSub = Struct.new(:subject, :callback, :unsubscribed) { def unsubscribe = (self.unsubscribed = true) }

  private

  def setup_reply_watcher
    @subscriptions = []
    @kv_entries = {}
    @kv_error = nil
    @logger = Object.new.tap { |log| log.define_singleton_method(:warn) { |*, **| nil } }
    @watcher = Rubyists::Leopard::Client::ReplyWatcher.new(
      client: build_fake_client, logger: @logger, client_id: 'cli42', default_bucket: 'default_rep', default_ttl: 60,
    )
  end

  def build_call(subject, msg_id, option, check_before_publish: false)
    spec = @watcher.build_spec(subject, msg_id, option, check_before_publish:)
    req = Rubyists::Leopard::Client::Request.new(subject:, msg_id:, headers: {}, transport: :jetstream, timeout: 1)
    [req, spec]
  end

  def run_notified_call(subject, msg_id, option, envelope)
    req, spec = build_call(subject, msg_id, option)
    @watcher.with_reply(req, spec) do
      notify_sub = req.headers[Rubyists::Leopard::NatsJetstreamReplyStore::NOTIFY_SUBJECT_HEADER]
      @subscriptions.first.callback.call(Struct.new(:subject, :data).new(notify_sub, JSON.generate(envelope)))
      pub_ack_result(req)
    end
  end

  def pub_ack_result(request, duplicate: false)
    ack = NATS::JetStream::PubAck.new(stream: 'ORDERS', seq: 1, duplicate:)
    Rubyists::Leopard::Client::Wire.pub_ack_success(request, ack)
  end

  def fake_entry(key, hash) = Struct.new(:key, :value).new(key, JSON.generate(hash))

  def build_fake_client
    subs = @subscriptions
    js = build_fake_js
    Object.new.tap do |nc|
      nc.define_singleton_method(:jetstream) { js }
      nc.define_singleton_method(:subscribe) { |subject, &blk| FakeSub.new(subject, blk, false).tap { |sub| subs << sub } }
    end
  end

  def build_fake_js
    kv_maker = method(:build_fake_kv)
    Object.new.tap { |js| js.define_singleton_method(:key_value) { |bucket| kv_maker.call(bucket) } }
  end

  def build_fake_kv(bucket)
    entries = @kv_entries
    err_reader = -> { @kv_error }
    Object.new.tap do |kv|
      kv.define_singleton_method(:get) do |key|
        raise err_reader.call if err_reader.call

        entries[[bucket, key]] || raise(NATS::KeyValue::KeyNotFoundError)
      end
    end
  end
end

class ClientReplyWatcherTest < Minitest::Test
  include ReplyWatcherTestHelpers

  def setup = setup_reply_watcher
  def teardown = @watcher.stop

  def test_opens_single_core_nats_subscription_across_calls_and_buckets
    ok_res = run_notified_call('orders.run', 'm1', { bucket: 'bucket_a' }, { status: 'ok', data: { from: 'a1' }, headers: {} })
    err_res = run_notified_call('orders.run', 'm2', { bucket: 'bucket_b' }, { status: 'error', code: '422', description: 'bad' })

    assert_equal ['_INBOX.leopard.cli42.*'], @subscriptions.map(&:subject)
    assert_equal({ 'from' => 'a1' }, ok_res.value!.data)
    assert_equal %w[422 bad], [err_res.failure.code, err_res.failure.description]
  end

  def test_pre_publish_kv_short_circuit_bypasses_publish_when_explicit_reply_exists
    @kv_entries[%w[default_rep orders.charge.ord-1]] = fake_entry('orders.charge.ord-1', { status: 'ok', data: { cached: true } })
    published = false
    req, spec = build_call('orders.charge', 'ord-1', true, check_before_publish: true)

    result = @watcher.with_reply(req, spec) { (published = true) && pub_ack_result(req) }

    refute published
    assert_empty @subscriptions
    assert_equal({ 'cached' => true }, result.value!.data)
  end

  def test_pre_publish_kv_lookup_error_propagates_without_publishing
    @kv_error = NATS::Timeout.new('kv timeout')
    published = false
    req, spec = build_call('orders.charge', 'ord-err', true, check_before_publish: true)

    assert_raises(NATS::Timeout) { @watcher.with_reply(req, spec) { (published = true) && pub_ack_result(req) } }
    refute published
  end

  def test_duplicate_pub_ack_recovers_reply_via_kv_polling
    req, spec = build_call('orders.charge', 'dup-1', true)
    writer = Thread.new do
      sleep 0.05
      @kv_entries[%w[default_rep orders.charge.dup-1]] = fake_entry('orders.charge.dup-1', { status: 'ok', data: { recovered: 99 } })
    end

    result = @watcher.with_reply(req, spec) { pub_ack_result(req, duplicate: true) }
    writer.join

    assert_equal({ 'recovered' => 99 }, result.value!.data)
  end

  def test_fetch_decodes_ok_error_and_not_found_by_subject_and_msg_id
    @kv_entries[%w[default_rep orders.run.ok1]] = fake_entry('orders.run.ok1', { status: 'ok', data: { v: 1 }, headers: {} })
    @kv_entries[%w[default_rep orders.run.err1]] = fake_entry('orders.run.err1', { status: 'error', code: '422', description: 'bad' })

    ok = @watcher.fetch(subject: 'orders.run', msg_id: 'ok1')
    err = @watcher.fetch(subject: 'orders.run', msg_id: 'err1')
    missing = @watcher.fetch(subject: 'orders.run', msg_id: 'nope')

    assert_equal [{ 'v' => 1 }, '422', :not_found], [ok.value!.data, err.failure.code, missing.failure.code]
  end

  def test_validates_reply_spec_and_unsubscribes_on_stop
    assert_raises(Rubyists::Leopard::ConfigurationError) { @watcher.build_spec('orders.run', 'm1', :invalid) }
    assert_raises(Rubyists::Leopard::ConfigurationError) { @watcher.build_spec('orders.run', 'm1', { bucket: 'bad.bucket' }) }

    run_notified_call('orders.run', 'm1', true, { status: 'ok', data: {} })
    @watcher.stop

    assert @subscriptions.first.unsubscribed
  end
end

class ClientReplyCodecTest < Minitest::Test
  def test_reply_key_avoids_dot_collisions_between_subject_and_msg_id
    k1 = Rubyists::Leopard::Client::ReplyCodec.reply_key_for('a.b', 'c')
    k2 = Rubyists::Leopard::Client::ReplyCodec.reply_key_for('a', 'b.c')
    k3 = Rubyists::Leopard::Client::ReplyCodec.reply_key_for('a', k2.delete_prefix('a.'))

    assert_equal 3, [k1, k2, k3].uniq.size
    assert_equal 'a.b.c', k1
  end

  def test_reply_key_reserves_hash_prefix_for_invalid_subjects
    invalid = 'orders:v1'
    digest = Digest::SHA256.hexdigest(invalid)
    k1 = Rubyists::Leopard::Client::ReplyCodec.reply_key_for(invalid, 'm1')
    k2 = Rubyists::Leopard::Client::ReplyCodec.reply_key_for(digest, 'm1')
    k3 = Rubyists::Leopard::Client::ReplyCodec.reply_key_for("h_#{digest}", 'm1')

    assert_equal 3, [k1, k2, k3].uniq.size
    assert_equal ["h_#{digest}.m1", "#{digest}.m1"], [k1, k2]
  end
end
