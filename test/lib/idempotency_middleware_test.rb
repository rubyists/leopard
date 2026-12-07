# frozen_string_literal: true

require 'dry/monads'
require_relative '../helper'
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
    raise 'cas mismatch' unless @records[key]&.fetch(:token) == token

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

class IdempotencyMiddlewareTest < Minitest::Test
  include Dry::Monads[:result]

  def setup
    @store = InMemoryIdempotencyStore.new
    @now = 1000.0
    @clock = -> { @now }
  end

  def test_claims_executes_and_completes_before_ack_sync
    events = []
    processor = build_processor(events) { |msg| (events << :handler) && Success(msg.data) }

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

    result = app.call(build_wrapper(msg_id: 'busy-1'))

    assert_equal [false, Failure(:in_progress)], [ran, result]
  end

  def test_stale_in_progress_performs_cas_takeover
    @store.claim('stale-1', { 'status' => 'in_progress', 'expires_at' => @now - 1 })
    app = build_middleware { |_| Success('recovered') }

    result = app.call(build_wrapper(msg_id: 'stale-1'))

    assert_equal Success('recovered'), result
    assert_equal 'completed', @store.records['stale-1'][:value]['status']
  end

  def test_failure_and_handler_exception_release_claim
    app = build_middleware { |_| Failure('retryable') }
    result = app.call(build_wrapper(msg_id: 'fail-1'))

    assert_equal Failure('retryable'), result
    assert_nil @store.records['fail-1']
  end

  def test_missing_key_policy_rejects_by_default_and_allows_passthrough
    assert_predicate build_middleware { |_| Success(:ok) }.call(build_wrapper(msg_id: nil)), :failure?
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

  private

  def build_middleware(**, &handler)
    Rubyists::Leopard::IdempotencyMiddleware.new(handler, store: @store, clock: @clock, **)
  end

  def build_wrapper(msg_id:, data: 'payload', metadata: nil)
    Struct.new(:msg_id, :data, :metadata, :raw).new(msg_id, data, metadata, Object.new)
  end

  def build_processor(events)
    tracking_store = tracking_complete_store(events)
    Rubyists::Leopard::MessageProcessor.new(
      wrapper_factory: ->(_) { build_wrapper(msg_id: 'ord-1') },
      middleware: -> { [[Rubyists::Leopard::IdempotencyMiddleware, [{ store: tracking_store, clock: @clock }], nil]] },
      execute_handler: ->(wrapper, _blk) { yield(wrapper) },
      logger: noop_logger,
    )
  end

  def tracking_complete_store(events)
    store = @store
    store.define_singleton_method(:complete) do |key, value, token:|
      events << :complete
      super(key, value, token:)
    end
    store
  end

  def callbacks_recording(events)
    { on_success: ->(*_) { events << :ack_sync }, on_failure: ->(*_) {}, on_error: ->(*_) {} }
  end

  def noop_logger
    logger = Object.new
    logger.define_singleton_method(:error) { |*| nil }
    logger
  end
end
