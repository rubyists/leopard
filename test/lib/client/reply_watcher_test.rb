# frozen_string_literal: true

require 'json'
require 'nats/client'
require_relative '../../helper'
require Rubyists::Leopard.libroot / 'leopard/client/reply_watcher'

class FakeKeyWatcher
  attr_reader :stopped

  def initialize
    @queue = Queue.new
    @stopped = false
  end

  def push(entry)
    @queue << entry
  end

  def updates(timeout: 0.1)
    entry = @queue.pop(timeout:)
    raise NATS::Timeout if entry.nil? && !@sentinel_sent

    entry
  end

  def stop
    @stopped = true
  end
end

class ClientReplyWatcherTest < Minitest::Test
  def setup
    @watch_calls = []
    @watchers_by_bucket = {}
    @kv_entries = {}
    @logger = Object.new.tap { |log| log.define_singleton_method(:warn) { |*, **| nil } }
    @watcher = build_watcher
  end

  def teardown
    @watcher.stop
  end

  def test_opens_one_watcher_per_bucket_and_routes_waiters_by_bucket_and_key
    q1 = @watcher.register(bucket: 'bucket_a', key: 'cli42.m1', ttl: 60)
    q2 = @watcher.register(bucket: 'bucket_a', key: 'cli42.m2', ttl: 60)
    q3 = @watcher.register(bucket: 'bucket_b', key: 'cli42.m1', ttl: 60)
    emit_entries

    assert_equal [%w[bucket_a cli42.>], %w[bucket_b cli42.>]], @watch_calls
    assert_equal [{ 'from' => 'a1' }, { 'from' => 'a2' }, { 'from' => 'b1' }], [
      await_data('bucket_a', 'cli42.m1', q1),
      await_data('bucket_a', 'cli42.m2', q2),
      await_data('bucket_b', 'cli42.m1', q3),
    ]
  end

  def test_fetch_decodes_ok_error_and_not_found
    @kv_entries[%w[default_rep cli42.ok1]] = fake_entry('cli42.ok1', { status: 'ok', data: { v: 1 }, headers: {} })
    @kv_entries[%w[default_rep cli42.err1]] = fake_entry('cli42.err1', { status: 'error', code: '422', description: 'bad' })

    ok = @watcher.fetch(msg_id: 'ok1')
    err = @watcher.fetch(msg_id: 'err1')
    missing = @watcher.fetch(msg_id: 'nope')

    assert_equal [{ 'v' => 1 }, '422', :not_found], [ok.value!.data, err.failure.code, missing.failure.code]
  end

  def test_validates_reply_spec_and_stops_all_watchers
    assert_raises(Rubyists::Leopard::ConfigurationError) { @watcher.build_spec('m1', :invalid) }
    assert_raises(Rubyists::Leopard::ConfigurationError) { @watcher.build_spec('m1', { bucket: 'bad.bucket' }) }

    @watcher.register(bucket: 'bucket_a', key: 'cli42.m1', ttl: 60)
    @watcher.stop

    assert @watchers_by_bucket['bucket_a'].stopped
  end

  private

  def build_watcher
    Rubyists::Leopard::Client::ReplyWatcher.new(
      jetstream: build_fake_js, logger: @logger, client_id: 'cli42', default_bucket: 'default_rep', default_ttl: 60,
    )
  end

  def emit_entries
    @watchers_by_bucket['bucket_a'].push(fake_entry('cli42.m1', { status: 'ok', data: { from: 'a1' }, headers: {} }))
    @watchers_by_bucket['bucket_a'].push(fake_entry('cli42.m2', { status: 'ok', data: { from: 'a2' }, headers: {} }))
    @watchers_by_bucket['bucket_b'].push(fake_entry('cli42.m1', { status: 'ok', data: { from: 'b1' }, headers: {} }))
  end

  def await_data(bucket, key, queue)
    req = Rubyists::Leopard::Client::Request.new(subject: 'orders.run', msg_id: key, transport: :jetstream, timeout: 1)
    @watcher.await(req, { bucket:, key:, ttl: 60 }, queue).value!.data
  end

  def fake_entry(key, hash)
    Struct.new(:key, :value).new(key, JSON.generate(hash))
  end

  def build_fake_js
    kv_maker = method(:build_fake_kv)
    Object.new.tap { |js| js.define_singleton_method(:key_value) { |bucket| kv_maker.call(bucket) } }
  end

  def build_fake_kv(bucket)
    watch_calls = @watch_calls
    watchers = @watchers_by_bucket
    entries = @kv_entries
    Object.new.tap do |kv|
      kv.define_singleton_method(:watch) { |pattern, **| (watch_calls << [bucket, pattern]) && (watchers[bucket] = FakeKeyWatcher.new) }
      kv.define_singleton_method(:get) { |key| entries[[bucket, key]] || raise(NATS::KeyValue::KeyNotFoundError) }
    end
  end
end
