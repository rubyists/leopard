# frozen_string_literal: true

require 'dry/monads'
require_relative '../helper'
require Rubyists::Leopard.libroot / 'leopard/codec_middleware'
require Rubyists::Leopard.libroot / 'leopard/idempotency_middleware'
require Rubyists::Leopard.libroot / 'leopard/message_processor'

class InMemoryIdempotencyStore
  attr_reader :records, :events

  def initialize
    @records = {}
    @rev = 0
    @events = []
  end

  def claim(key, value)
    @events << [:claim, key]
    return [:exists, @records[key]] if @records.key?(key)

    [:claimed, save(key, value)]
  end

  def complete(key, value, token:)
    @events << [:complete, key]
    raise Rubyists::Leopard::Idempotency::StoreError, 'cas mismatch' unless @records[key]&.fetch(:token) == token

    save(key, value)
  end

  def release(key, token:)
    @events << [:release, key]
    @records.delete(key) if @records[key]&.fetch(:token) == token
  end

  def takeover(key, value, token:)
    @events << [:takeover, key]
    return [:conflict, @records[key]] unless @records[key]&.fetch(:token) == token

    [:claimed, save(key, value)]
  end

  private

  def save(key, value)
    @rev += 1
    @records[key] = { value:, token: @rev }
    @rev
  end
end

module IdempotencyMiddlewareTestHelpers
  private

  def setup_store
    @store = InMemoryIdempotencyStore.new
    @now = 1000.0
    @clock = -> { @now }
  end

  def build_middleware(**, &handler)
    Rubyists::Leopard::IdempotencyMiddleware.new(handler, store: @store, clock: @clock, **)
  end

  def build_wrapper(msg_id:, data: 'payload', metadata: nil, raw: Object.new)
    Struct.new(:msg_id, :data, :metadata, :raw).new(msg_id, data, metadata, raw)
  end

  def build_processor_with_store(store)
    Rubyists::Leopard::MessageProcessor.new(
      wrapper_factory: ->(_) { build_wrapper(msg_id: 'ord-1') },
      middleware: -> { [[Rubyists::Leopard::IdempotencyMiddleware, [{ store:, clock: @clock }], nil]] },
      execute_handler: ->(wrapper, _blk) { yield(wrapper) },
      logger: noop_logger,
    )
  end

  def callbacks_recording(events)
    { on_success: ->(*_) { events << :ack_sync }, on_failure: ->(*_) { events << :nak }, on_error: ->(*_) { events << :term } }
  end

  def noop_logger
    Object.new.tap { |log| log.define_singleton_method(:error) { |*| nil } }
  end
end

class IdempotencyMiddlewareTest < Minitest::Test
  include Dry::Monads[:result]
  include IdempotencyMiddlewareTestHelpers

  def setup = setup_store

  def test_claims_executes_and_completes_before_ack_sync
    events = []
    @store.define_singleton_method(:complete) { |k, v, token:| (events << :complete) && super(k, v, token:) }
    processor = build_processor_with_store(@store) { |msg| (events << :handler) && Success(msg.data) }

    processor.process(:raw, proc {}, callbacks_recording(events))

    assert_equal %i[handler complete ack_sync], events
  end

  def test_completed_duplicate_skips_handler_and_returns_cached_success
    calls = 0
    app = build_middleware { |_| (calls += 1) && Success('first-result') }

    first = app.call(build_wrapper(msg_id: 'dup-1'))
    second = app.call(build_wrapper(msg_id: 'dup-1'))

    assert_equal [1, Success('first-result'), Success('first-result')], [calls, first, second]
  end

  def test_active_in_progress_returns_failure_without_running_handler
    @store.claim('busy-1', { 'status' => 'in_progress', 'expires_at' => @now + 20 })
    ran = false
    app = build_middleware { |_| (ran = true) && Success(:ok) }

    assert_equal [false, Failure(:in_progress)], [ran, app.call(build_wrapper(msg_id: 'busy-1'))]
  end

  def test_stale_in_progress_performs_cas_takeover
    @store.claim('stale-1', { 'status' => 'in_progress', 'expires_at' => @now - 1 })
    result = build_middleware { |_| Success('recovered') }.call(build_wrapper(msg_id: 'stale-1'))

    assert_equal Success('recovered'), result
    assert_equal 'completed', @store.records['stale-1'][:value]['status']
  end

  def test_failure_releases_claim
    result = build_middleware { |_| Failure('retryable') }.call(build_wrapper(msg_id: 'fail-1'))

    assert_equal Failure('retryable'), result
    assert_nil @store.records['fail-1']
  end

  def test_missing_key_policy_rejects_by_default_and_allows_passthrough
    result = build_middleware { |_| Success(:ok) }.call(build_wrapper(msg_id: nil))

    assert_equal Failure(code: '400', error: 'missing idempotency key', terminal: true), result
    assert_equal Success(:ok), build_middleware(on_missing_key: :passthrough) { |_| Success(:ok) }.call(build_wrapper(msg_id: nil))
  end

  def test_falls_back_to_jetstream_stream_sequence_key
    meta = Struct.new(:stream, :sequence).new('ORDERS', Struct.new(:stream).new(7))

    assert_equal Success(:ok), build_middleware { |_| Success(:ok) }.call(build_wrapper(msg_id: nil, metadata: meta))
  end

  def test_validates_configuration_options
    assert_raises(Rubyists::Leopard::ConfigurationError) { build_middleware(on_missing_key: :bad) { :ok } }
    assert_raises(Rubyists::Leopard::ConfigurationError) { build_middleware(lease_ttl: 0) { :ok } }
  end

  def test_explicit_shared_namespace_deduplicates_service_api_and_jetstream_deliveries
    calls = 0
    raw = Struct.new(:subject).new('orders.charge')
    app = build_middleware(namespace: 'orders.charge') { |_| (calls += 1) && Success('once') }
    meta = Struct.new(:consumer).new('orders-charge-worker')

    results = [nil, meta].map { |m| app.call(build_wrapper(msg_id: 'cut-1', metadata: m, raw:)) }

    assert_equal [1, [Success('once'), Success('once')]], [calls, results]
  end

  def test_replay_restores_only_allowlisted_response_headers_without_leaking_caller_or_arbitrary_headers
    calls, r1, r2, w2 = run_codec_header_replay
    expected_cached = {
      'Content-Type' => 'application/x-protobuf', 'Content-Encoding' => 'gzip',
      'Leopard-Proto-Type' => 'google.protobuf.Timestamp', 'X-Msgpack-Schema' => 'OrderV2'
    }

    assert_equal [1, Success("\x08\x96\x01".b), Success("\x08\x96\x01".b)], [calls, r1, r2]
    assert_equal expected_cached, @store.records['op-1'][:value]['headers']
    assert_equal ['google.protobuf.Timestamp', 'gzip', 'OrderV2', 'Bearer BOB', 't2', 'tenant-B', '_INBOX.podB.2', nil, nil],
      w2.headers.values_at('Leopard-Proto-Type', 'Content-Encoding', 'X-Msgpack-Schema', 'Authorization', 'traceparent',
        'Leopard-Tenant', 'Leopard-Notify-Subject', 'Set-Cookie', 'X-Debug')
  end

  def test_replay_preserves_retry_allowlisted_header_when_cache_has_no_replacement
    w1 = Struct.new(:msg_id, :data, :metadata, :raw, :headers).new('ct-1', '', nil, Object.new, { 'Nats-Msg-Id' => 'ct-1' })
    w2 = Struct.new(:msg_id, :data, :metadata, :raw, :headers)
      .new('ct-1', '', nil, Object.new, { 'Nats-Msg-Id' => 'ct-1', 'Content-Type' => 'application/json' })
    app = build_middleware { |_| Success('ok') }
    [w1, w2].each { |w| app.call(w) }

    assert_equal 'application/json', w2.headers['Content-Type']
  end

  private

  def run_codec_header_replay
    calls = 0
    wrappers = [
      codec_wrapper('op-1', '_INBOX.podA.1', 'Bearer ALICE', 't1', 'tenant-A'),
      codec_wrapper('op-1', '_INBOX.podB.2', 'Bearer BOB', 't2', 'tenant-B'),
    ]
    codec = DeclaredHeaderTestCodec.new(->(_) { (calls += 1) && Success("\x08\x96\x01".b) })
    app = Rubyists::Leopard::IdempotencyMiddleware.new(codec, store: @store, clock: @clock)
    r1, r2 = wrappers.map { |w| app.call(w) }
    [calls, r1, r2, wrappers.last]
  end

  def codec_wrapper(msg_id, notify_subject, auth, trace, tenant)
    hdrs = {
      'Nats-Msg-Id' => msg_id, 'Leopard-Notify-Subject' => notify_subject, 'Authorization' => auth, 'traceparent' => trace,
      'Leopard-Tenant' => tenant, 'Content-Type' => 'application/x-protobuf', 'Leopard-Proto-Type' => 'google.protobuf.Duration'
    }
    Struct.new(:msg_id, :data, :metadata, :raw, :headers).new(msg_id, '', nil, Object.new, hdrs)
  end
end

class DeclaredHeaderTestCodec < Rubyists::Leopard::CodecMiddleware
  def self.response_headers = %w[X-Msgpack-Schema]

  def call(wrapper)
    @app.call(wrapper).fmap do |bytes|
      wrapper.headers.merge!('Leopard-Proto-Type' => 'google.protobuf.Timestamp', 'Content-Encoding' => 'gzip',
        'X-Msgpack-Schema' => 'OrderV2', 'Set-Cookie' => 'session=ALICE', 'X-Debug' => '1')
      bytes
    end
  end
end

class IdempotencyMiddlewareResilienceTest < Minitest::Test
  include Dry::Monads[:result]
  include IdempotencyMiddlewareTestHelpers

  def setup = setup_store

  def test_namespaces_keys_per_consumer_so_independent_listeners_do_not_collide
    calls = []
    app = build_middleware { |w| (calls << w.metadata.consumer) && Success(w.metadata.consumer) }
    results = %w[billing audit].map { |name| app.call(build_wrapper(msg_id: 'evt-1', metadata: consumer_meta(name))) }

    assert_equal [%w[billing audit], [Success('billing'), Success('audit')]], [calls, results]
  end

  def test_transient_store_error_returns_failure_and_routes_to_nak_not_term
    events = []
    failing = Object.new
    failing.define_singleton_method(:claim) { |*, **| raise Rubyists::Leopard::Idempotency::StoreError, 'kv timeout' }
    result = build_processor_with_store(failing) { |_| Success(:ok) }.process(:raw, proc {}, callbacks_recording(events))

    assert_predicate result, :failure?
    assert_equal [:nak], events
  end

  def test_complete_failure_retains_claim_instead_of_releasing_successful_work
    @store.define_singleton_method(:complete) { |*, **| raise Rubyists::Leopard::Idempotency::StoreError, 'kv timeout' }
    result = build_middleware { |_| Success('charged') }.call(build_wrapper(msg_id: 'chg-1'))

    assert_predicate result, :failure?
    assert_equal 'in_progress', @store.records['chg-1'][:value]['status']
    refute_includes @store.events.map(&:first), :release
  end

  def test_outer_middleware_recovering_handler_error_routes_to_success_not_on_error
    events = []
    processor = Rubyists::Leopard::MessageProcessor.new(
      wrapper_factory: ->(_) { build_wrapper(msg_id: 'rec-1') },
      middleware: -> { [[recovery_middleware, [], nil]] },
      execute_handler: ->(*) { raise 'boom' },
      logger: noop_logger,
    )
    processor.process(:raw, proc {}, callbacks_recording(events))

    assert_equal [:ack_sync], events
  end

  def test_crash_before_complete_blocks_during_lease_and_reexecutes_after_expiry
    side_effects, during_lease, after_expiry = simulate_crash_before_complete

    assert_equal [Failure(:in_progress), Success('attempt-2'), %w[attempt-1 attempt-2]],
      [during_lease, after_expiry, side_effects]
    assert_equal 'completed', @store.records['crash-1'][:value]['status']
  end

  def test_handler_outliving_lease_allows_takeover_and_rejects_stale_complete
    worker1_result, worker2_result, side_effects = simulate_lease_expiry_during_handler

    assert_predicate worker1_result, :failure?
    assert_equal [Success('worker-2'), %i[first second], 'worker-2'],
      [worker2_result, side_effects, @store.records['slow-1'][:value]['result']]
  end

  private

  def simulate_crash_before_complete
    side_effects = []
    fail_once = stub_single_complete_failure
    app = build_middleware(lease_ttl: 30) { |_| (side_effects << "attempt-#{side_effects.size + 1}") && Success(side_effects.last) }
    app.call(build_wrapper(msg_id: 'crash-1'))
    during_lease = app.call(build_wrapper(msg_id: 'crash-1'))
    fail_once[0] = false
    @now += 31
    [side_effects, during_lease, app.call(build_wrapper(msg_id: 'crash-1'))]
  end

  def stub_single_complete_failure
    flag = [true]
    @store.define_singleton_method(:complete) do |k, v, token:|
      raise Rubyists::Leopard::Idempotency::StoreError, 'crashed' if flag[0]

      super(k, v, token:)
    end
    flag
  end

  def simulate_lease_expiry_during_handler
    entered = Queue.new
    release = Queue.new
    side_effects = []
    t1 = spawn_slow_worker(entered, release, side_effects)
    entered.pop
    @now += 31
    w2 = build_middleware(lease_ttl: 30) { |_| (side_effects << :second) && Success('worker-2') }.call(build_wrapper(msg_id: 'slow-1'))
    release << :go
    [t1.value, w2, side_effects]
  end

  def spawn_slow_worker(entered, release, side_effects)
    app = build_middleware(lease_ttl: 30) do |_|
      side_effects << :first
      entered << :ready
      release.pop
      Success('worker-1')
    end
    Thread.new { app.call(build_wrapper(msg_id: 'slow-1')) }
  end

  def consumer_meta(consumer)
    Struct.new(:consumer, :stream, :sequence).new(consumer, 'ORDERS', Struct.new(:stream).new(1))
  end

  def recovery_middleware
    Class.new do
      def initialize(app) = (@app = app)
      def call(wrapper) = @app.call(wrapper).or(Dry::Monads::Result::Success.new(:recovered))
    end
  end
end
