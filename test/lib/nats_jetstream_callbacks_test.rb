# frozen_string_literal: true

require_relative '../helper'
require Rubyists::Leopard.libroot / 'leopard/idempotency_middleware'
require Rubyists::Leopard.libroot / 'leopard/message_processor'
require Rubyists::Leopard.libroot / 'leopard/nats_jetstream_callbacks'
require Rubyists::Leopard.libroot / 'leopard/nats_jetstream_endpoint'
require 'dry/monads'

module NatsJetstreamCallbacksTestHelpers
  private

  def setup_callback_logger
    @logged = []
    @logger = Object.new
    @logger.define_singleton_method(:error) { |*args| @logged_ref << args }
    @logger.instance_variable_set(:@logged_ref, @logged)
  end

  def tracking_raw(events)
    raw = Object.new
    raw.define_singleton_method(:ack_sync) { |**| events << :ack_sync }
    raw.define_singleton_method(:nak) { |**| events << :nak }
    raw.define_singleton_method(:term) { |**| events << :term }
    raw
  end

  def endpoint(**overrides)
    Rubyists::Leopard::NatsJetstreamEndpoint.new(
      name: :events, subject: 'events.created', durable: 'events-consumer',
      batch: 1, fetch_timeout: 1, nak_delay: nil, ack_mode: :sync, ack_sync_timeout: 5,
      handler: proc {}, **overrides
    )
  end
end

class NatsJetstreamCallbacksTest < Minitest::Test
  include NatsJetstreamCallbacksTestHelpers

  def setup
    setup_callback_logger
    @builder = Rubyists::Leopard::NatsJetstreamCallbacks.new(logger: @logger)
  end

  def test_success_uses_ack_sync_by_default
    raw = Minitest::Mock.new
    raw.expect(:ack_sync, true, timeout: 5)
    @builder.callbacks_for(endpoint)[:on_success].call(Struct.new(:raw).new(raw), Dry::Monads::Result::Success.new(:ok))
    raw.verify
  end

  def test_success_uses_configured_ack_sync_timeout
    raw = Minitest::Mock.new
    raw.expect(:ack_sync, true, timeout: 12)
    @builder.callbacks_for(endpoint(ack_sync_timeout: 12))[:on_success].call(Struct.new(:raw).new(raw), Dry::Monads::Result::Success.new(:ok))
    raw.verify
  end

  def test_success_uses_async_ack_when_configured
    raw = Minitest::Mock.new
    raw.expect(:ack, true)
    @builder.callbacks_for(endpoint(ack_mode: :async))[:on_success].call(Struct.new(:raw).new(raw), Dry::Monads::Result::Success.new(:ok))
    raw.verify
  end

  def test_invalid_ack_mode_raises_configuration_error
    wrapper = Struct.new(:raw).new(Object.new)

    assert_raises(Rubyists::Leopard::ConfigurationError) do
      @builder.callbacks_for(endpoint(ack_mode: :invalid))[:on_success].call(wrapper, Dry::Monads::Result::Success.new(:ok))
    end
  end

  def test_ack_sync_failure_logs_and_reraises_without_calling_term
    raw, state = failing_ack_sync_message
    processor = processor_for(Struct.new(:raw).new(raw))

    err = assert_raises(RuntimeError) { processor.process(raw, proc {}, @builder.callbacks_for(endpoint)) }

    assert_equal ['ack timeout', false], [err.message, state[:termed]]
    assert_match(/synchronously acknowledge/, @logged.first.first)
  end

  def test_failure_logs_and_naks_with_optional_delay
    raw = Minitest::Mock.new
    raw.expect(:nak, true, delay: 3)
    @builder.callbacks_for(endpoint(nak_delay: 3))[:on_failure].call(Struct.new(:raw).new(raw), Dry::Monads::Result::Failure.new('retry'))
    raw.verify

    assert_match(/Error processing message/, @logged.first.first)
  end

  def test_error_logs_and_terms
    raw = Minitest::Mock.new
    raw.expect(:term, true)
    @builder.callbacks_for(endpoint)[:on_error].call(Struct.new(:raw).new(raw), RuntimeError.new('boom'))
    raw.verify

    assert_match(/Unhandled JetStream error/, @logged.first.first)
  end

  def test_settles_heartbeat_around_terminal_callback
    events = []
    wrapper = Struct.new(:raw).new(tracking_raw(events))

    @builder.callbacks_for(endpoint, heartbeat: tracking_heartbeat(events))[:on_success].call(
      wrapper, Dry::Monads::Result::Success.new(:ok)
    )

    assert_equal %i[settle ack_sync], events
  end

  private

  def failing_ack_sync_message
    state = { termed: false }
    raw = Object.new
    raw.define_singleton_method(:ack_sync) { |**| raise 'ack timeout' }
    raw.define_singleton_method(:term) { state[:termed] = true }
    [raw, state]
  end

  def processor_for(wrapper)
    Rubyists::Leopard::MessageProcessor.new(
      wrapper_factory: ->(_) { wrapper }, middleware: -> { [] },
      execute_handler: ->(*) { Dry::Monads::Result::Success.new(:ok) }, logger: @logger
    )
  end

  def tracking_heartbeat(events)
    heartbeat = Object.new
    heartbeat.define_singleton_method(:settle) { |&blk| (events << :settle) && blk.call }
    heartbeat
  end
end

class NatsJetstreamCallbacksDurableReplyTest < Minitest::Test
  include NatsJetstreamCallbacksTestHelpers

  def setup = setup_callback_logger

  def test_writes_durable_success_reply_before_ack_sync
    events = []
    builder = Rubyists::Leopard::NatsJetstreamCallbacks.new(logger: @logger, reply_store: tracking_reply_store(events))
    wrapper = Struct.new(:raw, :reply_key).new(tracking_raw(events), 'cli1.msg-1')

    builder.callbacks_for(endpoint)[:on_success].call(wrapper, Dry::Monads::Result::Success.new(done: true))

    assert_equal %i[write_success ack_sync], events
  end

  def test_skips_ack_sync_when_durable_success_reply_write_fails
    events = []
    reply_store = Object.new
    reply_store.define_singleton_method(:write_success) { |*, **| raise 'kv timeout' }
    builder = Rubyists::Leopard::NatsJetstreamCallbacks.new(logger: @logger, reply_store:)
    wrapper = Struct.new(:raw, :reply_key).new(tracking_raw(events), 'cli1.msg-1')

    assert_raises(RuntimeError) { builder.callbacks_for(endpoint)[:on_success].call(wrapper, Dry::Monads::Result::Success.new(:ok)) }
    assert_empty events
  end

  def test_writes_failure_reply_only_on_final_delivery
    events = []
    callbacks = Rubyists::Leopard::NatsJetstreamCallbacks.new(logger: @logger, reply_store: tracking_reply_store(events))
      .callbacks_for(endpoint, max_deliver: 2)
    raw = tracking_raw(events)

    [[1, 'retry'], [2, :in_progress], [2, 'final']].each do |attempt, reason|
      callbacks[:on_failure].call(meta_wrapper(raw, attempt), Dry::Monads::Result::Failure.new(reason))
    end

    assert_equal %i[nak nak write_failure nak], events
  end

  def test_writes_error_reply_before_term
    events = []
    builder = Rubyists::Leopard::NatsJetstreamCallbacks.new(logger: @logger, reply_store: tracking_reply_store(events))
    builder.callbacks_for(endpoint)[:on_error].call(meta_wrapper(tracking_raw(events), 1), RuntimeError.new('boom'))

    assert_equal %i[write_error term], events
  end

  def test_terminal_failure_writes_reply_immediately_and_terms_even_with_unlimited_deliveries
    events = []
    callbacks = Rubyists::Leopard::NatsJetstreamCallbacks.new(logger: @logger, reply_store: tracking_reply_store(events))
      .callbacks_for(endpoint, max_deliver: -1)
    rejection = Dry::Monads::Result::Failure.new(code: '400', description: 'bad frame', terminal: true)

    callbacks[:on_failure].call(meta_wrapper(tracking_raw(events), 1), rejection)

    assert_equal %i[write_failure term], events
    assert_match(/Terminating permanently rejected JetStream message/, @logged.first.first)
  end

  def test_string_terminal_value_remains_retryable_via_nak
    events = []
    callbacks = Rubyists::Leopard::NatsJetstreamCallbacks.new(logger: @logger, reply_store: tracking_reply_store(events))
      .callbacks_for(endpoint, max_deliver: -1)
    non_bool = Dry::Monads::Result::Failure.new(code: '400', description: 'bad frame', terminal: 'true')

    callbacks[:on_failure].call(meta_wrapper(tracking_raw(events), 1), non_bool)

    assert_equal %i[nak], events
  end

  def test_missing_idempotency_key_failure_writes_reply_and_terms_instead_of_retrying
    events = []
    callbacks = Rubyists::Leopard::NatsJetstreamCallbacks.new(logger: @logger, reply_store: tracking_reply_store(events))
      .callbacks_for(endpoint, max_deliver: -1)
    callbacks[:on_failure].call(meta_wrapper(tracking_raw(events), 1), missing_key_rejection)

    assert_equal %i[write_failure term], events
  end

  def test_terminal_failure_naks_when_durable_reply_write_fails
    events = []
    failing_store = Object.new.tap { |s| s.define_singleton_method(:write_failure) { |*, **| raise 'kv timeout' } }
    callbacks = Rubyists::Leopard::NatsJetstreamCallbacks.new(logger: @logger, reply_store: failing_store)
      .callbacks_for(endpoint, max_deliver: -1)
    callbacks[:on_failure].call(meta_wrapper(tracking_raw(events), 1), missing_key_rejection)

    assert_equal %i[nak], events
    assert_match(/Failed to write durable JetStream error reply/, @logged.first.first)
  end

  private

  def missing_key_rejection
    Rubyists::Leopard::IdempotencyMiddleware.new(->(_) { flunk }, store: Object.new).call(Struct.new(:msg_id, :metadata).new(nil, nil))
  end

  def meta_wrapper(raw, num_delivered)
    Struct.new(:raw, :reply_key, :metadata).new(raw, 'cli1.msg-1', Struct.new(:num_delivered).new(num_delivered))
  end

  def tracking_reply_store(events)
    store = Object.new
    store.define_singleton_method(:write_success) { |*, **| events << :write_success }
    store.define_singleton_method(:write_failure) { |*, **| events << :write_failure }
    store.define_singleton_method(:write_error) { |*, **| events << :write_error }
    store
  end
end
