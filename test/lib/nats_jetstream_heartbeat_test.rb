# frozen_string_literal: true

require_relative '../helper'
require Rubyists::Leopard.libroot / 'leopard/nats_jetstream_endpoint'
require Rubyists::Leopard.libroot / 'leopard/nats_jetstream_heartbeat'

class NatsJetstreamHeartbeatTest < Minitest::Test
  def test_interval_for_defaults_to_half_of_default_ack_wait
    endpoint = Rubyists::Leopard::NatsJetstreamEndpoint.new(name: :events)

    assert_in_delta 15.0, Rubyists::Leopard::NatsJetstreamHeartbeat.interval_for(endpoint)
  end

  def test_interval_for_derives_from_consumer_ack_wait
    endpoint = Rubyists::Leopard::NatsJetstreamEndpoint.new(name: :events, consumer: { ack_wait: 10 })

    assert_in_delta 5.0, Rubyists::Leopard::NatsJetstreamHeartbeat.interval_for(endpoint)
  end

  def test_interval_for_respects_explicit_interval_and_false_opt_out
    custom = Rubyists::Leopard::NatsJetstreamEndpoint.new(name: :events, in_progress_interval: 0.25)
    disabled = Rubyists::Leopard::NatsJetstreamEndpoint.new(name: :events, in_progress_interval: false)

    assert_in_delta 0.25, Rubyists::Leopard::NatsJetstreamHeartbeat.interval_for(custom)
    assert_nil Rubyists::Leopard::NatsJetstreamHeartbeat.interval_for(disabled)
  end

  def test_interval_for_prefers_bound_consumer_ack_wait
    endpoint = Rubyists::Leopard::NatsJetstreamEndpoint.new(name: :events)

    assert_in_delta 0.5, Rubyists::Leopard::NatsJetstreamHeartbeat.interval_for(endpoint, ack_wait: 1)
  end

  def test_interval_for_rejects_explicit_interval_not_shorter_than_ack_wait
    endpoint = Rubyists::Leopard::NatsJetstreamEndpoint.new(name: :events, in_progress_interval: 2)

    assert_raises(Rubyists::Leopard::ConfigurationError) do
      Rubyists::Leopard::NatsJetstreamHeartbeat.interval_for(endpoint, ack_wait: 1)
    end
  end

  def test_interval_for_rejects_non_positive_or_invalid_values
    zero = Rubyists::Leopard::NatsJetstreamEndpoint.new(name: :events, in_progress_interval: 0)
    negative = Rubyists::Leopard::NatsJetstreamEndpoint.new(name: :events, in_progress_interval: -1)

    assert_raises(Rubyists::Leopard::ConfigurationError) { Rubyists::Leopard::NatsJetstreamHeartbeat.interval_for(zero) }
    assert_raises(Rubyists::Leopard::ConfigurationError) { Rubyists::Leopard::NatsJetstreamHeartbeat.interval_for(negative) }
  end

  def test_sends_in_progress_during_work_and_stops_after_settle
    events = []
    heartbeat = build_heartbeat(events, interval: 0.02)

    run_and_settle(heartbeat, events)

    assert_includes events, :in_progress
    assert_equal :ack_sync, events.last
  end

  def test_logs_and_survives_in_progress_errors
    warnings = []
    logger = Object.new
    logger.define_singleton_method(:warn) { |*args| warnings << args }
    raw_msg = Object.new
    raw_msg.define_singleton_method(:in_progress) { raise 'transient' }
    heartbeat = Rubyists::Leopard::NatsJetstreamHeartbeat.new(raw_msg:, interval: 0.01, logger:)

    heartbeat.run { sleep 0.04 }

    refute_empty warnings
    assert_match(/in_progress/, warnings.first.first)
  end

  private

  def build_heartbeat(events, interval:)
    raw_msg = Object.new
    raw_msg.define_singleton_method(:in_progress) { events << :in_progress }
    Rubyists::Leopard::NatsJetstreamHeartbeat.new(raw_msg:, interval:, logger: noop_logger)
  end

  def run_and_settle(heartbeat, events)
    heartbeat.run do |guard|
      sleep 0.07
      guard.settle { events << :ack_sync }
      sleep 0.05
    end
  end

  def noop_logger
    logger = Object.new
    logger.define_singleton_method(:warn) { |*| nil }
    logger
  end
end
