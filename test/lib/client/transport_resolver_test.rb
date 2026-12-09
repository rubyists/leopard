# frozen_string_literal: true

require 'nats/client'
require_relative '../../helper'
require Rubyists::Leopard.libroot / 'leopard/client/transport_resolver'

class ClientTransportResolverTest < Minitest::Test
  def setup
    @logs = []
    @logger = Object.new
    @logger.define_singleton_method(:info) { |msg, **kw| @logs_ref << [msg, kw] }
    @logger.instance_variable_set(:@logs_ref, @logs)
  end

  def test_resolves_jetstream_when_stream_captures_subject_and_caches_permanently
    probes = 0
    js = Object.new
    js.define_singleton_method(:find_stream_name_by_subject) { |_| (probes += 1) && 'ORDERS' }
    resolver = Rubyists::Leopard::Client::TransportResolver.new(jetstream: js, logger: @logger)

    assert_equal %i[jetstream jetstream], [resolver.resolve('orders.created'), resolver.resolve('orders.created')]
    assert_equal 1, probes
    assert_equal [{ subject: 'orders.created', transport: :jetstream, reason: 'captured by stream ORDERS' }], [@logs.first.last]
  end

  def test_resolves_service_api_when_no_stream_captures_subject
    js = Object.new
    js.define_singleton_method(:find_stream_name_by_subject) { |_| raise NATS::JetStream::Error::NotFound }
    resolver = Rubyists::Leopard::Client::TransportResolver.new(jetstream: js, logger: @logger)

    assert_equal :service_api, resolver.resolve('echo')
    assert_equal 'no JetStream stream captures subject', @logs.first.last[:reason]
  end

  def test_raises_and_leaves_subject_uncached_when_jetstream_unavailable
    outcomes = [NATS::JetStream::Error::ServiceUnavailable.new, NATS::IO::NoRespondersError.new('no responders'), 'ORDERS']
    js = Object.new
    js.define_singleton_method(:find_stream_name_by_subject) { |_| (nxt = outcomes.shift).is_a?(Exception) ? raise(nxt) : nxt }
    resolver = Rubyists::Leopard::Client::TransportResolver.new(jetstream: js, logger: @logger)

    assert_raises(NATS::JetStream::Error::ServiceUnavailable) { resolver.resolve('orders.created') }
    assert_raises(NATS::IO::NoRespondersError) { resolver.resolve('orders.created') }
    assert_equal :jetstream, resolver.resolve('orders.created')
  end

  def test_invalidate_and_ttl_expiry_trigger_reprobe
    now = 100.0
    probes = 0
    js = Object.new
    js.define_singleton_method(:find_stream_name_by_subject) { |_| (probes += 1) && 'ORDERS' }
    resolver = Rubyists::Leopard::Client::TransportResolver.new(jetstream: js, logger: @logger, resolution_ttl: 5, clock: -> { now })

    resolver.resolve('orders.created')
    now += 6
    resolver.resolve('orders.created')
    resolver.invalidate('orders.created', reason: 'migrated')

    assert_equal [:jetstream, 3], [resolver.resolve('orders.created'), probes]
  end

  def test_concurrent_first_calls_share_a_single_probe_per_subject
    probes = 0
    started = Queue.new
    release = Queue.new
    js = build_gated_js(started, release) { (probes += 1) && 'ORDERS' }
    resolver = Rubyists::Leopard::Client::TransportResolver.new(jetstream: js, logger: @logger)

    threads = Array.new(5) { Thread.new { resolver.resolve('orders.created') } }
    started.pop
    sleep 0.05
    release << true

    assert_equal [Array.new(5, :jetstream), 1], [threads.map(&:value), probes]
  end

  def test_stale_in_flight_probe_does_not_overwrite_post_invalidation_cache
    started, release = Array.new(2) { Queue.new }
    probes = 0
    js = build_gated_js(started, release) { (probes += 1) == 1 ? 'ORDERS' : raise(NATS::JetStream::Error::NotFound) }
    resolver = Rubyists::Leopard::Client::TransportResolver.new(jetstream: js, logger: @logger)
    t1 = Thread.new { resolver.resolve('orders.created') }
    started.pop
    resolver.invalidate('orders.created', reason: 'cutover')
    2.times { release << true }
    t1.join

    assert_equal :service_api, resolver.resolve('orders.created')
  end

  private

  def build_gated_js(started, release)
    js = Object.new
    js.define_singleton_method(:find_stream_name_by_subject) do |_|
      started << true
      release.pop
      yield
    end
    js
  end
end
