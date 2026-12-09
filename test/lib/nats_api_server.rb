# frozen_string_literal: true

require_relative '../helper'
require Rubyists::Leopard.libroot / 'leopard/nats_api_server'
require Rubyists::Leopard.libroot / 'leopard/message_processor'

describe 'Rubyists::Leopard::NatsApiServer' do # rubocop:disable Metrics/BlockLength
  before do
    @klass = Class.new do
      include Rubyists::Leopard::NatsApiServer
    end

    # Create an instance of the class to test instance methods
    @instance = @klass.new

    mod = Rubyists::Leopard::NatsApiServer
    cm  = mod::ClassMethods
    cm.const_set(:Success, mod::Success) unless cm.const_defined?(:Success)
    cm.const_set(:Failure, mod::Failure) unless cm.const_defined?(:Failure)
    @logger = Object.new
    @logger.define_singleton_method(:error) { |*| nil }
  end

  it 'registers an endpoint' do
    blk = proc {}
    @klass.endpoint(:foo, &blk)

    assert_equal 1, @klass.endpoints.length
    endpoint = @klass.endpoints.first

    assert_equal :foo, endpoint.name
    assert_equal :foo, endpoint.subject
    assert_nil endpoint.queue
    assert_nil endpoint.group
    assert_equal blk, endpoint.handler
  end

  it 'registers an endpoint with options' do
    blk = proc {}
    @klass.endpoint(:foo, subject: 'bar', queue: 'q', &blk)

    assert_equal 1, @klass.endpoints.length
    endpoint = @klass.endpoints.first

    assert_equal :foo, endpoint.name
    assert_equal 'bar', endpoint.subject
    assert_equal 'q', endpoint.queue
    assert_nil endpoint.group
    assert_equal blk, endpoint.handler
  end

  it 'defaults transport to :service_api' do
    assert_equal :service_api, @klass.transport
  end

  it 'allows top-level transport :jetstream declaration with default options' do
    @klass.transport :jetstream, batch: 3, ack_sync_timeout: 8, consumer: { ack_wait: 20 }
    @klass.endpoint(:events, subject: 'events.created') { |msg| Dry::Monads::Success(msg.data) }

    assert_equal :jetstream, @klass.transport
    ep = @klass.jetstream_endpoints.first

    assert_equal 'events.created', ep.subject
    assert_equal Rubyists::Leopard::NatsJetstreamEndpoint.derive_durable_name('events.created'), ep.durable
    assert_equal 3, ep.batch
    assert_equal 8, ep.ack_sync_timeout
    assert_equal({ ack_wait: 20 }, ep.consumer)
  end

  it 'raises ConfigurationError for unknown transport' do
    assert_raises(Rubyists::Leopard::ConfigurationError) { @klass.transport :unknown }
    assert_raises(Rubyists::Leopard::ConfigurationError) { @klass.endpoint(:foo, transport: :unknown) { :ok } }
  end

  it 'rejects durable: false on JetStream endpoints' do
    @klass.transport :jetstream

    assert_raises(Rubyists::Leopard::ConfigurationError) do
      @klass.endpoint(:events, durable: false) { :ok }
    end
  end

  it 'emits a deprecation notice for jetstream_endpoint while preserving behavior' do
    blk = proc {}
    warnings = []
    @klass.config.logger = Object.new
    @klass.config.logger.define_singleton_method(:warn) { |msg| warnings << msg }

    assert_output('', /\[DEPRECATION\].*jetstream_endpoint/) do
      @klass.jetstream_endpoint(
        :events,
        stream: 'EVENTS', subject: 'events.created', durable: 'events-consumer',
        consumer: { max_deliver: 5 }, batch: 10, fetch_timeout: 2, nak_delay: 1, &blk
      )
    end

    assert_match(/DEPRECATION/, warnings.first)
    endpoint = @klass.jetstream_endpoints.first

    assert_equal [:events, 'EVENTS', 'events.created', 'events-consumer'],
      [endpoint.name, endpoint.stream, endpoint.subject, endpoint.durable]
    assert_equal [{ max_deliver: 5 }, 10, 2, 1, blk],
      [endpoint.consumer, endpoint.batch, endpoint.fetch_timeout, endpoint.nak_delay, endpoint.handler]
  end

  it 'preserves legacy endpoint-name durable default for jetstream_endpoint when durable is omitted' do
    assert_output('', /\[DEPRECATION\]/) do
      @klass.jetstream_endpoint(:events, subject: 'events.created') { |msg| Dry::Monads::Success(msg.data) }
    end

    assert_equal 'events', @klass.jetstream_endpoints.first.durable
  end

  it 'cleans up started transports if a later transport fails to start' do
    @klass.endpoint(:health) { :ok }
    @klass.endpoint(:events, transport: :jetstream, subject: 'events.created') { :ok }

    stopped = []
    good = Object.new
    good.define_singleton_method(:start) { nil }
    good.define_singleton_method(:stop) { stopped << :good }
    good.define_singleton_method(:service) { Object.new }
    bad = Object.new
    bad.define_singleton_method(:start) { raise 'js boom' }
    bad.define_singleton_method(:stop) { stopped << :bad }

    worker = @klass.new
    worker.define_singleton_method(:connect_client) { |_| @client = Object.new }
    worker.define_singleton_method(:build_transport) { |name, *_, **_| name == :service_api ? good : bad }

    assert_raises(RuntimeError) { worker.setup_worker(nats_url: 'nats://localhost:4222') }
    assert_equal %i[bad good], stopped
  end

  it 'skips Service API registration for pure JetStream workers' do
    @klass.transport :jetstream
    @klass.endpoint(:events, subject: 'events.created', durable: 'events-worker') { |msg| Dry::Monads::Success(msg.data) }

    services_called = false
    fake_consumer = Object.new
    fake_consumer.define_singleton_method(:start) { nil }
    fake_consumer.define_singleton_method(:stop) { nil }
    consumer_class = Object.new
    consumer_class.define_singleton_method(:new) { |**_| fake_consumer }

    services = Object.new
    services.define_singleton_method(:add) { |*_| services_called = true }
    client = Struct.new(:services, :jetstream, :subscription_executor, :closed).new(services, Object.new, nil, false)
    client.define_singleton_method(:close) { self.closed = true }

    worker = @klass.new
    worker.define_singleton_method(:connect_client) { |_| @client = client }
    worker.define_singleton_method(:jetstream_consumer_class) { consumer_class }
    worker.setup_worker(nats_url: 'nats://localhost:4222')

    refute services_called
    assert_nil worker.instance_variable_get(:@service)
    assert_equal fake_consumer, worker.instance_variable_get(:@jetstream_consumer)
    assert_includes @klass.send(:prometheus_metrics, [worker]), 'leopard_subject_busy_slots'

    worker.stop

    assert client.closed
  end

  it 'resolves transport precedence: endpoint > runtime > top-level > :service_api' do
    @klass.transport :service_api
    @klass.endpoint(:default_ep) { :ok }
    @klass.endpoint(:pinned_srv, transport: :service_api) { :ok }
    @klass.endpoint(:pinned_js, transport: :jetstream) { :ok }

    worker = @klass.new
    by_default = worker.send(:partition_endpoints, nil)
    by_runtime = worker.send(:partition_endpoints, :jetstream)

    assert_equal %i[default_ep pinned_srv], by_default[:service_api].map(&:name)
    assert_equal [:pinned_js], by_default[:jetstream].map(&:name)
    assert_equal [:pinned_srv], by_runtime[:service_api].map(&:name)
    assert_equal %i[default_ep pinned_js], by_runtime[:jetstream].map(&:name)
  end

  it 'registers a group' do
    @klass.group :math, queue: 'math'

    assert_equal({ math: { name: :math, parent: nil, queue: 'math' } }, @klass.groups)
  end

  it 'registers an endpoint with a group' do
    blk = proc {}
    @klass.group :math
    @klass.endpoint(:add, group: :math, &blk)

    assert_equal 1, @klass.endpoints.length
    endpoint = @klass.endpoints.first

    assert_equal :add, endpoint.name
    assert_equal :add, endpoint.subject
    assert_nil endpoint.queue
    assert_equal :math, endpoint.group
    assert_equal blk, endpoint.handler
  end

  it 'adds middleware' do
    blk = proc {}
    @klass.use(String, 1, foo: :bar, &blk)

    assert_equal [[String, [1], { foo: :bar }, blk]], @klass.middleware
  end

  it 'forwards keyword arguments to server middleware initializers' do
    seen = []
    kw_mw = Class.new do
      def initialize(app, tag:, sink:)
        @app = app
        @tag = tag
        @sink = sink
      end

      def call(wrapper) = (@sink << @tag) && @app.call(wrapper)
    end
    @klass.use kw_mw, tag: :proto, sink: seen
    processor = Rubyists::Leopard::MessageProcessor.new(
      wrapper_factory: ->(raw) { raw }, middleware: -> { @klass.middleware },
      execute_handler: ->(_msg, blk) { blk.call }, logger: @logger
    )
    processor.process(:raw, proc { Dry::Monads::Success(:ok) }, callback_set)

    assert_equal [:proto], seen
  end

  it 'dispatches through middleware in reverse order' do # rubocop:disable Metrics/BlockLength
    order = []
    mw1 = Class.new do
      def initialize(app) = (@app = app)

      def call(wrapper)
        wrapper.log << :mw1
        @app.call(wrapper)
      end
    end
    mw2 = Class.new do
      def initialize(app) = (@app = app)

      def call(wrapper)
        wrapper.log << :mw2
        @app.call(wrapper)
      end
    end
    @klass.use mw1
    @klass.use mw2

    @instance = @klass.new

    raw = Struct.new(:data, :header).new('raw_message', {})
    wrapper = Struct.new(:raw, :log).new(raw, order)

    handler = proc { |wrapper|
      wrapper.log << :handler
      Dry::Monads::Success(:ok)
    }
    processor = Rubyists::Leopard::MessageProcessor.new(
      wrapper_factory: ->(*) { wrapper },
      middleware: -> { @klass.middleware },
      execute_handler: ->(message, block) { block.call(message) },
      logger: @logger,
    )
    processor.process(raw, handler, on_success: ->(*_) {}, on_failure: ->(*_) {}, on_error: ->(*_) {})

    assert_equal %i[mw1 mw2 handler], order
  end

  it 'executes a handler and routes Success to the success callback' do
    result = Dry::Monads::Success(:ok)
    wrapper = Object.new
    success = nil
    processor = processor_for(wrapper:, result:)

    processor.process(:raw, proc { |message| message }, callback_set(on_success: ->(message, value) { success = [message, value] }))

    assert_equal [wrapper, result], success
  end

  it 'routes raised errors to the error callback' do
    err = nil
    wrapper = Object.new
    processor = Rubyists::Leopard::MessageProcessor.new(
      wrapper_factory: ->(*) { wrapper },
      middleware: -> { [] },
      execute_handler: ->(*) { raise 'boom' },
      logger: @logger,
    )
    processor.process(:raw, proc {}, callback_set(on_error: ->(_message, raised) { err = raised }))

    assert_instance_of RuntimeError, err
    assert_equal 'boom', err.message
  end

  it 'routes Success results unchanged to the success callback' do
    wrapper = Minitest::Mock.new
    on_success = Minitest::Mock.new
    result = Rubyists::Leopard::NatsApiServer::Success.new('ok')
    on_success.expect(:call, nil, [wrapper, result])
    processor_for(wrapper:, result:).process(:raw, proc { |message| message }, callback_set(on_success:, on_failure: ->(*_) {}))
    on_success.verify
  end

  it 'routes Failure results unchanged to the failure callback' do
    wrapper = Minitest::Mock.new
    on_failure = Minitest::Mock.new
    result = Rubyists::Leopard::NatsApiServer::Failure.new('fail')
    on_failure.expect(:call, nil, [wrapper, result])
    processor_for(wrapper:, result:).process(:raw, proc { |message| message }, callback_set(on_success: ->(*_) {}, on_failure:))
    on_failure.verify
  end

  it 'passes hash failures through unchanged' do
    err = { code: 422, description: 'invalid' }
    wrapper = Object.new
    result = Rubyists::Leopard::NatsApiServer::Failure.new(err)
    received = nil
    processor_for(wrapper:, result:).process(
      :raw,
      proc { |message| message },
      callback_set(on_success: ->(*_) {}, on_failure: ->(_wrapper, failure_result) { received = failure_result.failure }),
    )

    assert_equal err, received
  end

  it 'injects the configured failure log policy into request/reply callbacks' do
    policy = Minitest::Mock.new
    wrapper = Minitest::Mock.new
    @klass.config.request_reply_failure_log_policy = policy
    policy.expect(:call, nil, ['fail'])
    wrapper.expect(:respond_with_error, nil, ['fail'])

    @instance.send(:request_reply_callbacks).callbacks[:on_failure].call(
      wrapper,
      Rubyists::Leopard::NatsApiServer::Failure.new('fail'),
    )

    policy.verify
    wrapper.verify
  end

  def processor_for(wrapper:, result:)
    Rubyists::Leopard::MessageProcessor.new(
      wrapper_factory: ->(*) { wrapper },
      middleware: -> { [] },
      execute_handler: ->(*) { result },
      logger: @logger,
    )
  end

  def callback_set(on_success: ->(*_) {}, on_failure: ->(*_) {}, on_error: ->(*_) {})
    { on_success:, on_failure:, on_error: }
  end

  describe 'prometheus metrics' do # rubocop:disable Metrics/BlockLength
    let(:semaphore_struct) { Struct.new(:available_permits) }
    let(:queue_struct) { Struct.new(:pending_size) { def size = pending_size } }
    let(:handler_struct) do
      Struct.new(:concurrency_semaphore, :pending_queue, :processing_concurrency) do
        def instance_variable_get(name)
          return processing_concurrency if name == :@processing_concurrency

          super
        end
      end
    end
    let(:executor_struct) { Struct.new(:active_count, :max_length, :queue_length) }
    let(:client_struct) { Struct.new(:subscription_executor) }
    let(:endpoint_struct) do
      Struct.new(:subject) do
        def initialize(subject, handler)
          super(subject)
          @handler = handler
        end
      end
    end
    let(:service_struct) { Struct.new(:endpoints) }
    let(:worker_struct) do
      Struct.new(:service, :client) do
        def instance_variable_get(name)
          return service if name == :@service
          return client if name == :@client

          super
        end
      end
    end
    let(:expected_metrics) do
      <<~METRICS
        # HELP leopard_subject_busy_slots Thread slots actively processing a message for this subject on this worker
        # TYPE leopard_subject_busy_slots gauge
        leopard_subject_busy_slots{subject="alpha",worker="0"} 1
        leopard_subject_busy_slots{subject="beta",worker="0"} 0
        leopard_subject_busy_slots{subject="alpha",worker="1"} 2

        # HELP leopard_subject_capacity_slots Total thread slots allocated for this subject on this worker
        # TYPE leopard_subject_capacity_slots gauge
        leopard_subject_capacity_slots{subject="alpha",worker="0"} 2
        leopard_subject_capacity_slots{subject="beta",worker="0"} 2
        leopard_subject_capacity_slots{subject="alpha",worker="1"} 2

        # HELP leopard_subject_pending_messages Messages waiting to acquire a processing slot for this subject on this worker
        # TYPE leopard_subject_pending_messages gauge
        leopard_subject_pending_messages{subject="alpha",worker="0"} 3
        leopard_subject_pending_messages{subject="beta",worker="0"} 1
        leopard_subject_pending_messages{subject="alpha",worker="1"} 2

        # HELP leopard_executor_active_threads Approximate number of active threads in the subscription executor (concurrent-ruby active_count is approximate)
        # TYPE leopard_executor_active_threads gauge
        leopard_executor_active_threads{worker="0"} 5
        leopard_executor_active_threads{worker="1"} 10

        # HELP leopard_executor_max_threads Maximum threads in the subscription executor; queued_tasks goes positive when sum of capacity_slots across subjects exceeds this value
        # TYPE leopard_executor_max_threads gauge
        leopard_executor_max_threads{worker="0"} 24
        leopard_executor_max_threads{worker="1"} 24

        # HELP leopard_executor_queued_tasks Tasks holding a semaphore permit but waiting for a free executor thread; nonzero only when the executor pool is fully saturated
        # TYPE leopard_executor_queued_tasks gauge
        leopard_executor_queued_tasks{worker="0"} 0
        leopard_executor_queued_tasks{worker="1"} 2
      METRICS
    end

    it 'renders prometheus metrics from the erb template' do
      workers = [
        worker_struct.new(
          service_struct.new([
            endpoint_struct.new('alpha', handler_struct.new(semaphore_struct.new(1), queue_struct.new(3), 2)),
            endpoint_struct.new('beta', handler_struct.new(semaphore_struct.new(2), queue_struct.new(1), 2)),
          ]),
          client_struct.new(executor_struct.new(5, 24, 0)),
        ),
        worker_struct.new(
          service_struct.new([
            endpoint_struct.new('alpha', handler_struct.new(semaphore_struct.new(0), queue_struct.new(2), 2)),
          ]),
          client_struct.new(executor_struct.new(10, 24, 2)),
        ),
      ]

      assert_equal expected_metrics, @klass.send(:prometheus_metrics, workers)
    end

    it 'serializes hash metrics payloads before writing the response' do
      client = Object.new
      response = nil
      client.define_singleton_method(:write) { |payload| response = payload }

      @klass.stub(:prometheus_metrics, { error: 'boom' }) do
        @klass.send(:write_metrics_response, client, 'GET /metrics HTTP/1.1', [])
      end

      expected_body = '{"error":"boom"}'
      expected_response = "HTTP/1.1 200 OK\r\n" \
                          "Content-Type: application/json\r\n" \
                          "Content-Length: #{expected_body.bytesize}\r\n\r\n#{expected_body}"

      assert_equal expected_response, response
    end
  end
end
