# frozen_string_literal: true

require_relative '../helper'
require Rubyists::Leopard.libroot / 'leopard/transports'

class TransportsRegistryTest < Minitest::Test
  def test_default_transport_is_service_api
    assert_equal :service_api, Rubyists::Leopard::Transports::DEFAULT
  end

  def test_normalize_accepts_service_api_variants
    assert_equal :service_api, Rubyists::Leopard::Transports.normalize(:service_api)
    assert_equal :service_api, Rubyists::Leopard::Transports.normalize('service_api')
  end

  def test_normalize_accepts_jetstream_variants
    assert_equal :jetstream, Rubyists::Leopard::Transports.normalize(:jetstream)
    assert_equal :jetstream, Rubyists::Leopard::Transports.normalize('jetstream')
  end

  def test_fetch_returns_transport_classes
    assert_equal Rubyists::Leopard::Transports::ServiceApi, Rubyists::Leopard::Transports.fetch(:service_api)
    assert_equal Rubyists::Leopard::Transports::JetStream, Rubyists::Leopard::Transports.fetch('jetstream')
  end

  def test_normalize_raises_configuration_error_for_unknown_transport
    assert_raises(Rubyists::Leopard::ConfigurationError) { Rubyists::Leopard::Transports.normalize(:kafka) }
    assert_raises(Rubyists::Leopard::ConfigurationError) { Rubyists::Leopard::Transports.normalize(nil) }
  end
end

class JetStreamTransportBuildTest < Minitest::Test
  def test_builds_endpoint_with_group_subject_and_collision_resistant_durable
    built = Rubyists::Leopard::Transports::JetStream.build_endpoint(grouped_endpoint, groups: nested_groups)

    assert_equal 'mammal.feline.sound', built.subject
    assert_equal Rubyists::Leopard::NatsJetstreamEndpoint.derive_durable_name('mammal.feline.sound'), built.durable
    assert_equal [:sync, 5, 1], [built.ack_mode, built.ack_sync_timeout, built.batch]
  end

  def test_derived_durables_do_not_collide_for_distinct_subjects
    dot = Rubyists::Leopard::NatsJetstreamEndpoint.derive_durable_name('orders.created')
    dash = Rubyists::Leopard::NatsJetstreamEndpoint.derive_durable_name('orders-created')
    star = Rubyists::Leopard::NatsJetstreamEndpoint.derive_durable_name('events.*')
    gt = Rubyists::Leopard::NatsJetstreamEndpoint.derive_durable_name('events.>')

    refute_equal dot, dash
    refute_equal star, gt
  end

  def test_raises_configuration_error_for_duplicate_durables_in_listener
    eps = [
      endpoint_for(name: :a, subject: 'a.1', transport_opts: { durable: 'shared' }),
      endpoint_for(name: :b, subject: 'b.1', transport_opts: { durable: 'shared' }),
    ]

    args = { client: Object.new, endpoints: eps, groups: {}, process_message: ->(*_) {}, logger: Object.new }

    assert_raises(Rubyists::Leopard::ConfigurationError) { Rubyists::Leopard::Transports::JetStream.new(**args) }
  end

  def test_raises_configuration_error_when_durable_is_false
    assert_raises(Rubyists::Leopard::ConfigurationError) do
      Rubyists::Leopard::Transports::JetStream.build_endpoint(endpoint_for(transport_opts: { durable: false }))
    end
  end

  def test_raises_argument_error_for_undefined_group
    assert_raises(ArgumentError) do
      Rubyists::Leopard::Transports::JetStream.build_endpoint(grouped_endpoint, groups: {})
    end
  end

  def test_merges_mixed_string_and_symbol_consumer_keys_with_endpoint_precedence
    ep = endpoint_for(transport_opts: { batch: 4, consumer: { 'ack_wait' => 1, 'max_deliver' => 7 } })
    defaults = { batch: 2, ack_sync_timeout: 9, consumer: { ack_wait: 45, max_deliver: 3 } }

    built = Rubyists::Leopard::Transports::JetStream.build_endpoint(ep, default_options: defaults)

    assert_equal [4, 9], [built.batch, built.ack_sync_timeout]
    assert_equal({ ack_wait: 1, max_deliver: 7 }, built.consumer)
  end

  private

  def nested_groups
    {
      mammal: { name: :mammal, parent: nil, queue: nil },
      feline: { name: :feline, parent: :mammal, queue: :meow },
    }
  end

  def grouped_endpoint
    endpoint_for(name: :sound, subject: :sound, group: :feline)
  end

  def endpoint_for(name: :events, subject: 'orders.created', group: nil, transport_opts: {})
    stub = Struct.new(:name, :subject, :group, :transport, :transport_opts, :handler, keyword_init: true)
    stub.new(name:, subject:, group:, transport: :jetstream, transport_opts:, handler: proc {})
  end
end

class ServiceApiTransportTest < Minitest::Test
  def test_skips_service_registration_when_endpoints_empty
    services = Minitest::Mock.new
    client = Struct.new(:services).new(services)
    adapter = Rubyists::Leopard::Transports::ServiceApi.new(
      client:, endpoints: [], groups: {}, service_opts: {}, service_name: 'Test',
      process_message: ->(*_) {}, callbacks: Object.new
    )

    assert_nil adapter.start
    assert_nil adapter.service
    assert_empty adapter.subject_metrics(0)
    services.verify
  end
end
