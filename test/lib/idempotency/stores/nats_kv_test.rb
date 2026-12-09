# frozen_string_literal: true

require 'nats/client'
require_relative '../../../helper'
require Rubyists::Leopard.libroot / 'leopard/idempotency/stores/nats_kv'

class NatsKvStoreTest < Minitest::Test
  Store = Rubyists::Leopard::Idempotency::Stores::NatsKv

  def test_normalize_key_preserves_valid_keys_and_hashes_unsafe_keys
    assert_equal 'order-123_abc.v1', Store.normalize_key('order-123_abc.v1')
    assert_equal Digest::SHA256.hexdigest('EVENTS:42'), Store.normalize_key('EVENTS:42')
    assert_equal Digest::SHA256.hexdigest('.leading'), Store.normalize_key('.leading')
  end

  def test_rejects_invalid_bucket_name
    assert_raises(Rubyists::Leopard::ConfigurationError) { Store.new(bucket: 'bad.bucket') }
  end

  def test_bind_or_create_bucket_creates_missing_bucket
    calls = []
    js = Object.new
    js.define_singleton_method(:key_value) { |_| raise NATS::KeyValue::BucketNotFoundError }
    js.define_singleton_method(:create_key_value) { |**opts| calls << opts }

    Store.bind_or_create_bucket(js, bucket: 'orders_kv', ttl: 60, bucket_options: { replicas: 1 })

    assert_equal [{ bucket: 'orders_kv', ttl: 60, replicas: 1 }], calls
  end

  def test_claim_returns_claimed_revision_when_absent
    kv = Minitest::Mock.new
    kv.expect(:create, 7, ['order-1', '{"status":"in_progress"}'])
    store = Store.new(kv_bucket: kv)

    assert_equal [:claimed, 7], store.claim('order-1', { 'status' => 'in_progress' })
    kv.verify
  end

  def test_claim_returns_existing_record_on_sequence_conflict
    entry = Struct.new(:value, :revision).new('{"status":"completed","result":"ok"}', 9)
    kv = Object.new
    kv.define_singleton_method(:create) { |*, **| raise NATS::KeyValue::KeyWrongLastSequenceError, 'exists' }
    kv.define_singleton_method(:get) { |_| entry }
    store = Store.new(kv_bucket: kv)

    assert_equal [:exists, { value: { 'status' => 'completed', 'result' => 'ok' }, token: 9 }],
      store.claim('order-1', { 'status' => 'in_progress' })
  end

  def test_complete_and_release_use_cas_revision
    kv = Minitest::Mock.new
    kv.expect(:update, 8, ['order-1', '{"status":"completed"}'], last: 7)
    kv.expect(:delete, true, ['order-1'], last: 8)
    store = Store.new(kv_bucket: kv)

    assert_equal 8, store.complete('order-1', { 'status' => 'completed' }, token: 7)
    store.release('order-1', token: 8)
    kv.verify
  end

  def test_takeover_returns_claimed_or_conflict
    kv = Object.new
    kv.define_singleton_method(:update) { |*, **| raise NATS::KeyValue::KeyWrongLastSequenceError, 'race' }
    kv.define_singleton_method(:get) { |_| Struct.new(:value, :revision).new('{"status":"in_progress"}', 12) }
    store = Store.new(kv_bucket: kv)

    assert_equal [:conflict, { value: { 'status' => 'in_progress' }, token: 12 }],
      store.takeover('order-1', { 'status' => 'in_progress' }, token: 11)
  end

  def test_complete_and_claim_round_trip_binary_ascii_8bit_result
    binary = "\x08\xFF\x00\xFE".b
    store = Store.new(kv_bucket: build_memory_kv)
    store.complete('bin-1', { 'status' => 'completed', 'result' => binary }, token: 1)
    status, existing = store.claim('bin-1', { 'status' => 'in_progress' })
    res = existing[:value]['result']

    assert_equal [:exists, binary, Encoding::ASCII_8BIT], [status, res, res.encoding]
  end

  private

  def build_memory_kv
    stored = {}
    Object.new.tap do |kv|
      kv.define_singleton_method(:update) { |key, val, last:| (stored[key] = [val, last + 1]) && (last + 1) }
      kv.define_singleton_method(:create) { |*, **| raise NATS::KeyValue::KeyWrongLastSequenceError, 'exists' }
      kv.define_singleton_method(:get) { |key| Struct.new(:value, :revision).new(*stored[key]) }
    end
  end
end
