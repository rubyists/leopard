# frozen_string_literal: true

require_relative '../helper'
require Rubyists::Leopard.libroot / 'leopard/nats_jetstream_consumer'
require Rubyists::Leopard.libroot / 'leopard/nats_jetstream_endpoint'

module NatsJetstreamConsumerTestHelpers
  private

  def consumer_with(jetstream:, logger: Object.new)
    Rubyists::Leopard::NatsJetstreamConsumer.new(jetstream:, endpoints: [], logger:, process_message: ->(*_) {})
  end

  def base_endpoint_attributes
    {
      name: :events, stream: 'EVENTS', subject: 'events.created', durable: 'events-consumer',
      batch: 1, fetch_timeout: 1, nak_delay: nil, handler: proc {}
    }
  end
end

class NatsJetstreamConsumerTest < Minitest::Test
  include NatsJetstreamConsumerTestHelpers

  def setup
    @consumer = consumer_with(jetstream: Object.new)
  end

  def test_consumer_config_preserves_protected_keys
    assert_equal 'events-consumer', symbol_key_config[:durable_name]
    assert_equal 'events.created', symbol_key_config[:filter_subject]
    assert_equal 'explicit', symbol_key_config[:ack_policy]
  end

  def test_consumer_config_keeps_safe_symbol_key_overrides
    assert_equal 30, symbol_key_config[:ack_wait]
    assert_equal 5, symbol_key_config[:max_deliver]
  end

  def test_consumer_config_strips_protected_string_keys
    refute_includes string_key_config.keys, 'durable_name'
    refute_includes string_key_config.keys, 'filter_subject'
    refute_includes string_key_config.keys, 'ack_policy'
  end

  def test_consumer_config_keeps_safe_string_key_overrides
    assert_equal 100, string_key_config['max_ack_pending']
  end

  def test_consumer_config_derives_sanitized_durable_name_when_omitted_or_true
    omitted = Rubyists::Leopard::NatsJetstreamEndpoint.new(**base_endpoint_attributes, durable: nil)
    enabled = Rubyists::Leopard::NatsJetstreamEndpoint.new(**base_endpoint_attributes, durable: true)
    expected = Rubyists::Leopard::NatsJetstreamEndpoint.derive_durable_name('events.created')

    assert_equal expected, @consumer.send(:consumer_config, omitted)[:durable_name]
    assert_equal expected, @consumer.send(:consumer_config, enabled)[:durable_name]
  end

  def test_durable_false_raises_configuration_error
    non_durable = Rubyists::Leopard::NatsJetstreamEndpoint.new(**base_endpoint_attributes, durable: false)

    assert_raises(Rubyists::Leopard::ConfigurationError) { @consumer.send(:consumer_config, non_durable) }
  end

  private

  def symbol_key_config
    @symbol_key_config ||= @consumer.send(:consumer_config, endpoint_with_consumer(symbol_key_overrides))
  end

  def string_key_config
    @string_key_config ||= @consumer.send(:consumer_config, endpoint_with_consumer(string_key_overrides))
  end

  def endpoint_with_consumer(consumer)
    Rubyists::Leopard::NatsJetstreamEndpoint.new(**base_endpoint_attributes, consumer:)
  end

  def symbol_key_overrides
    { durable_name: 'override', filter_subject: 'override.subject', ack_policy: 'none', ack_wait: 30, max_deliver: 5 }
  end

  def string_key_overrides
    { 'durable_name' => 'override', 'filter_subject' => 'override.subject', 'ack_policy' => 'none', 'max_ack_pending' => 100 }
  end
end

class NatsJetstreamConsumerLifecycleTest < Minitest::Test
  include NatsJetstreamConsumerTestHelpers

  def test_start_endpoint_logs_and_reraises_when_the_endpoint_fails_to_start
    logged = []
    logger = Object.new
    logger.define_singleton_method(:error) { |*args| logged << args }
    ep = Rubyists::Leopard::NatsJetstreamEndpoint.new(**base_endpoint_attributes, consumer: nil)

    assert_raises(NoMethodError) { consumer_with(jetstream: Object.new, logger:).send(:start_endpoint, ep) }
    assert_match(/failed to start/, logged.first.first)
  end

  def test_build_subscription_omits_stream_when_nil
    calls = []
    jetstream = Object.new
    jetstream.define_singleton_method(:pull_subscribe) { |*args, **kwargs| calls << [args, kwargs] }
    ep = Rubyists::Leopard::NatsJetstreamEndpoint.new(**base_endpoint_attributes, stream: nil, durable: nil)
    derived = Rubyists::Leopard::NatsJetstreamEndpoint.derive_durable_name('events.created')

    consumer_with(jetstream:).send(:build_subscription, ep)

    expected = { durable_name: derived, filter_subject: 'events.created', ack_policy: 'explicit' }

    assert_equal [['events.created', derived], { config: expected }], calls.first
  end

  def test_build_subscription_ensures_consumer_and_passes_stream_when_set
    calls = []
    jetstream = Object.new
    jetstream.define_singleton_method(:consumer_info) { |stream, durable| calls << [:consumer_info, stream, durable] }
    jetstream.define_singleton_method(:pull_subscribe) { |*args, **kwargs| calls << [:pull_subscribe, args, kwargs] }
    ep = Rubyists::Leopard::NatsJetstreamEndpoint.new(**base_endpoint_attributes, stream: 'EVENTS')

    consumer_with(jetstream:).send(:build_subscription, ep)

    assert_equal [
      [:consumer_info, 'EVENTS', 'events-consumer'],
      [:pull_subscribe, %w[events.created events-consumer], { stream: 'EVENTS' }],
    ], calls
  end

  def test_stop_joins_threads_before_unsubscribing_subscriptions
    order = []
    consumer = consumer_with(jetstream: Object.new)
    thread = Object.new
    thread.define_singleton_method(:join) { order << :join }
    subscription = Object.new
    subscription.define_singleton_method(:unsubscribe) { order << :unsubscribe }
    consumer.threads << thread
    consumer.subscriptions << subscription

    consumer.stop

    assert_equal %i[join unsubscribe], order
  end

  def test_start_cleans_up_earlier_endpoints_when_later_endpoint_fails
    events = []
    ep1 = Rubyists::Leopard::NatsJetstreamEndpoint.new(**base_endpoint_attributes, stream: nil, durable: 'd1')
    ep2 = Rubyists::Leopard::NatsJetstreamEndpoint.new(**base_endpoint_attributes, stream: nil, durable: 'd2')
    consumer = failing_second_endpoint_consumer([ep1, ep2], events)

    assert_raises(RuntimeError) { consumer.start }
    assert_equal %i[join unsubscribe], events
  end

  def test_consume_batch_heartbeats_buffered_messages_while_first_executes
    ticks = { m1: 0, m2: 0 }
    msgs = %i[m1 m2].map { |id| build_heartbeat_msg(id, ticks) }
    sub = Object.new
    sub.define_singleton_method(:fetch) { |*, **| msgs }
    consumer = Rubyists::Leopard::NatsJetstreamConsumer.new(
      jetstream: Object.new, endpoints: [], logger: noop_logger,
      process_message: ->(msg, _h, _cb) { sleep 0.06 if msg == msgs.first }
    )

    consumer.send(:consume_batch, sub, Rubyists::Leopard::NatsJetstreamEndpoint.new(**base_endpoint_attributes, batch: 2), 0.015)

    assert_operator ticks[:m2], :>=, 1
  end

  private

  def failing_second_endpoint_consumer(endpoints, events)
    opts = { jetstream: failing_second_js(events), endpoints:, logger: noop_logger, process_message: ->(*_) {} }
    Rubyists::Leopard::NatsJetstreamConsumer.new(**opts, thread_factory: fake_thread_factory(events))
  end

  def failing_second_js(events)
    count = 0
    js = Object.new
    js.define_singleton_method(:pull_subscribe) do |*, **|
      raise 'second failed' if (count += 1) == 2

      Object.new.tap { |sub| sub.define_singleton_method(:unsubscribe) { events << :unsubscribe } }
    end
    js
  end

  def fake_thread_factory(events)
    Object.new.tap do |factory|
      factory.define_singleton_method(:new) { |&_blk| Object.new.tap { |t| t.define_singleton_method(:join) { events << :join } } }
    end
  end

  def build_heartbeat_msg(id, ticks)
    msg = Object.new
    msg.define_singleton_method(:in_progress) { ticks[id] += 1 }
    msg
  end

  def noop_logger
    logger = Object.new
    logger.define_singleton_method(:error) { |*| nil }
    logger.define_singleton_method(:warn) { |*| nil }
    logger
  end
end
