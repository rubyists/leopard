# frozen_string_literal: true

require_relative '../helper'
require Rubyists::Leopard.libroot / 'leopard/message_processor'
require Rubyists::Leopard.libroot / 'leopard/nats_jetstream_callbacks'
require Rubyists::Leopard.libroot / 'leopard/nats_jetstream_endpoint'
require 'dry/monads'

class NatsJetstreamCallbacksTest < Minitest::Test
  def setup
    @logged = []
    @logger = Object.new
    @logger.define_singleton_method(:error) { |*args| @logged_ref << args }
    @logger.instance_variable_set(:@logged_ref, @logged)
    @builder = Rubyists::Leopard::NatsJetstreamCallbacks.new(logger: @logger)
  end

  def test_success_uses_ack_sync_by_default
    raw = Minitest::Mock.new
    raw.expect(:ack_sync, true, timeout: 5)
    wrapper = Struct.new(:raw).new(raw)

    @builder.callbacks_for(endpoint)[:on_success].call(wrapper, Dry::Monads::Result::Success.new(:ok))

    raw.verify
  end

  def test_success_uses_configured_ack_sync_timeout
    raw = Minitest::Mock.new
    raw.expect(:ack_sync, true, timeout: 12)
    wrapper = Struct.new(:raw).new(raw)

    @builder.callbacks_for(endpoint(ack_sync_timeout: 12))[:on_success].call(wrapper, Dry::Monads::Result::Success.new(:ok))

    raw.verify
  end

  def test_success_uses_async_ack_when_configured
    raw = Minitest::Mock.new
    raw.expect(:ack, true)
    wrapper = Struct.new(:raw).new(raw)

    @builder.callbacks_for(endpoint(ack_mode: :async))[:on_success].call(wrapper, Dry::Monads::Result::Success.new(:ok))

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
    wrapper = Struct.new(:raw).new(raw)

    @builder.callbacks_for(endpoint(nak_delay: 3))[:on_failure].call(wrapper, Dry::Monads::Result::Failure.new('retry'))
    raw.verify

    assert_match(/Error processing message/, @logged.first.first)
  end

  def test_error_logs_and_terms
    raw = Minitest::Mock.new
    raw.expect(:term, true)
    wrapper = Struct.new(:raw).new(raw)

    @builder.callbacks_for(endpoint)[:on_error].call(wrapper, RuntimeError.new('boom'))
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
      wrapper_factory: ->(_) { wrapper },
      middleware: -> { [] },
      execute_handler: ->(*) { Dry::Monads::Result::Success.new(:ok) },
      logger: @logger,
    )
  end

  def tracking_raw(events)
    raw = Object.new
    raw.define_singleton_method(:ack_sync) { |**| events << :ack_sync }
    raw
  end

  def tracking_heartbeat(events)
    heartbeat = Object.new
    heartbeat.define_singleton_method(:settle) { |&blk| (events << :settle) && blk.call }
    heartbeat
  end

  def endpoint(**overrides)
    Rubyists::Leopard::NatsJetstreamEndpoint.new(
      name: :events, subject: 'events.created', durable: 'events-consumer',
      batch: 1, fetch_timeout: 1, nak_delay: nil, ack_mode: :sync, ack_sync_timeout: 5,
      handler: proc {}, **overrides
    )
  end
end
