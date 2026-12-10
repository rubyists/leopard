# frozen_string_literal: true

require 'open3'
require 'rbconfig'
require 'zlib'
require_relative '../helper'
require Rubyists::Leopard.libroot / 'leopard/json_middleware'
require Rubyists::Leopard.libroot / 'leopard/client'
require Rubyists::Leopard.libroot / 'leopard/message_wrapper'
require Rubyists::Leopard.libroot / 'leopard/nats_api_server'
require Rubyists::Leopard.libroot / 'leopard/nats_request_reply_callbacks'

class CustomBinaryTestCodec < Rubyists::Leopard::CodecMiddleware
  def call(env) = @app.call(env)
end

class JsonMiddlewareServerTest < Minitest::Test
  include Dry::Monads[:result]

  def test_inherits_codec_middleware_and_supports_standalone_require
    output, status = Open3.capture2(
      RbConfig.ruby, '-Ilib', '-rleopard/json_middleware', '-e',
      'print Rubyists::Leopard::JsonMiddleware.codec?'
    )

    assert_equal [true, true, true, 'true'], [
      Rubyists::Leopard::JsonMiddleware < Rubyists::Leopard::CodecMiddleware,
      Rubyists::Leopard::JsonMiddleware.codec?,
      status.success?,
      output,
    ]
  end

  def test_server_decodes_json_and_encodes_non_string_success_with_content_type
    wrapper = build_wrapper('{"id":42}')
    mw = Rubyists::Leopard::JsonMiddleware.new(->(w) { Success(received: w.data['id']) })

    result = mw.call(wrapper)

    assert_equal [Success('{"received":42}'), 'application/json'], [result, wrapper.headers['Content-Type']]
  end

  def test_server_supports_symbolize_names_and_preserves_string_results_and_custom_json_media_type
    wrapper = build_wrapper('{"id":7}', { 'Content-Type' => 'application/vnd.api+json' })
    seen = nil
    mw = Rubyists::Leopard::JsonMiddleware.new(->(w) { (seen = w.data) && Success('plain-ok') }, symbolize_names: true)

    result = mw.call(wrapper)

    assert_equal [{ id: 7 }, Success('plain-ok'), 'application/vnd.api+json'], [seen, result, wrapper.headers['Content-Type']]
  end

  def test_server_passes_invalid_json_through_leniently_and_rejects_terminally_when_strict
    lenient = Rubyists::Leopard::JsonMiddleware.new(->(w) { Success(w.data) }).call(build_wrapper('not-json'))
    rejection = Rubyists::Leopard::JsonMiddleware.new(->(_) { flunk }, strict: true).call(build_wrapper('{broken'))

    assert_equal [Success('not-json'), true, ['400', true]],
      [lenient, rejection.failure?, rejection.failure.values_at(:code, :terminal)]
  end

  def test_server_passes_non_json_content_type_frames_through_untouched
    binary = "\x08\x96\x01\xFF".b
    wrapper = build_wrapper(binary, { 'Content-Type' => 'application/x-protobuf' })
    mw = Rubyists::Leopard::JsonMiddleware.new(->(w) { Success(w.data) })

    assert_equal Success(binary), mw.call(wrapper)
    assert_equal 'application/x-protobuf', wrapper.headers['Content-Type']
  end

  def test_server_encodes_json_response_after_binary_upload_request
    binary = "\x89PNG\r\n".b
    wrapper = build_wrapper(binary, { 'Content-Type' => 'application/octet-stream' })
    handler = lambda do |w|
      w.headers['Content-Type'] = 'application/json'
      Success(bytes: w.data.bytesize)
    end

    assert_equal [Success('{"bytes":6}'), binary], [Rubyists::Leopard::JsonMiddleware.new(handler).call(wrapper), wrapper.data]
  end

  def test_server_decodes_wrapper_data_transformed_by_outer_gunzip_middleware
    wrapper = build_wrapper(Zlib.gzip('{"zipped":true}'), { 'Content-Type' => 'application/json' })
    inner = Rubyists::Leopard::JsonMiddleware.new(->(w) { Success(w.data) })
    result = (wrapper.data = Zlib.gunzip(wrapper.data)) && inner.call(wrapper)

    assert_equal [Success('{"zipped":true}'), { 'zipped' => true }], [result, wrapper.data]
  end

  def test_unencoded_hash_with_text_plain_replies_500_on_server_and_raises_type_error_on_client
    err = run_text_plain_server_hash_reply
    client = Rubyists::Leopard::Client.new(client: Object.new, transport: :service_api).use(Rubyists::Leopard::JsonMiddleware)

    assert_equal '500', err[:code]
    assert_raises(TypeError) { client.call(:echo, { a: 1 }, headers: { 'Content-Type' => 'text/plain' }) }
  end

  private

  def run_text_plain_server_hash_reply
    replied = nil
    raw = Struct.new(:data, :header).new('hi', { 'Content-Type' => 'text/plain' })
    raw.define_singleton_method(:respond_with_error) { |payload| replied = payload }
    wrapper = Rubyists::Leopard::MessageWrapper.new(raw)
    result = Rubyists::Leopard::JsonMiddleware.new(->(_) { Success(a: 1) }).call(wrapper)
    Rubyists::Leopard::NatsRequestReplyCallbacks.new(logger: Object.new, failure_log_policy: ->(_) {}).callbacks[:on_success]
      .call(wrapper, result)
    replied
  end

  def build_wrapper(body, headers = {})
    Rubyists::Leopard::MessageWrapper.new(Struct.new(:data, :header).new(body, headers))
  end
end

class JsonMiddlewareClientAndDefaultResolutionTest < Minitest::Test
  include Dry::Monads[:result]

  def setup = Rubyists::Leopard::JsonMiddleware.reset_deprecation_warnings!
  def teardown = Rubyists::Leopard::JsonMiddleware.reset_deprecation_warnings!

  def test_client_encodes_request_payload_and_decodes_success_and_error_json_bodies
    sent, res, err = run_client_json_roundtrip

    assert_equal ['{"v":1}', 'application/json'], [sent[:payload], sent[:headers]['Content-Type']]
    assert_equal({ 'ok' => true }, res.value!.data)
    assert_equal({ 'field' => 'v' }, err.failure.data)
  end

  def test_client_skips_non_json_and_preserves_pub_ack_hashes
    req = Rubyists::Leopard::Client::Request.new(subject: 'evt', payload: "\x01".b, headers: { 'Content-Type' => 'application/x-protobuf' })
    ack_res = Rubyists::Leopard::Client::Response.new(data: { stream: 'S', seq: 1 }, headers: {})
    mw = Rubyists::Leopard::JsonMiddleware.new(->(_) { Success(ack_res) })

    assert_equal({ stream: 'S', seq: 1 }, mw.call(req).value!.data)
    assert_equal "\x01".b, req.payload
  end

  def test_client_strict_mode_returns_error_response_on_malformed_json_reply
    req = Rubyists::Leopard::Client::Request.new(subject: 's', payload: nil, headers: {}, transport: :service_api, msg_id: 'm1')
    bad_res = build_response('{broken')
    result = Rubyists::Leopard::JsonMiddleware.new(->(_) { Success(bad_res) }, strict: true).call(req)

    assert_predicate result, :failure?
    assert_instance_of Rubyists::Leopard::Client::ErrorResponse, result.failure
    assert_equal ['400', '{broken'], [result.failure.code, result.failure.data]
  end

  def test_default_resolution_orders_json_correctly_and_warns_once_per_scope
    warnings, logger = recording_logger
    user_mw = [Object, [], {}, nil]

    s1 = Rubyists::Leopard::JsonMiddleware.resolve_server_stack([user_mw], logger:)
    Rubyists::Leopard::JsonMiddleware.resolve_server_stack([user_mw], logger:)
    c1 = Rubyists::Leopard::JsonMiddleware.resolve_client_stack([user_mw], logger:)
    Rubyists::Leopard::JsonMiddleware.resolve_client_stack([user_mw], logger:)

    assert_equal [[Rubyists::Leopard::JsonMiddleware, Object], [Object, Rubyists::Leopard::JsonMiddleware], 2],
      [s1.map(&:first), c1.map(&:first), warnings.size]
    assert_match(/DEPRECATION.*JsonMiddleware/, warnings.first)
  end

  def test_explicit_codec_suppresses_default_json_middleware_and_warning
    warnings, logger = recording_logger
    explicit = [[CustomBinaryTestCodec, [], {}, nil]]

    assert_equal explicit, Rubyists::Leopard::JsonMiddleware.resolve_server_stack(explicit, logger:)
    assert_equal explicit, Rubyists::Leopard::JsonMiddleware.resolve_client_stack(explicit, logger:)
    assert_empty warnings
  end

  def test_fetch_reply_runs_codec_middleware_without_invoking_non_codec_middleware
    calls = 0
    non_codec = Class.new(Rubyists::Leopard::Middleware) { define_method(:call) { |r| (calls += 1) && @app.call(r) } }
    watcher = fake_reply_watcher('{"echo":"from-kv"}')
    client = Rubyists::Leopard::Client.new(client: Object.new, reply_watcher: watcher).use(non_codec).use(Rubyists::Leopard::JsonMiddleware)

    result = client.fetch_reply('orders.get', 'msg-1')

    assert_equal [0, { 'echo' => 'from-kv' }], [calls, result.value!.data]
  end

  def test_fetch_reply_uses_decode_response_without_invoking_strict_outbound_call
    strict_codec = Class.new(Rubyists::Leopard::CodecMiddleware) do
      def call(req) = req.payload.nil? ? reject('nil outbound payload') : @app.call(req)
      def decode_response(res) = res.fmap { |r| r.with(data: "decoded:#{r.data}") }
    end
    client = Rubyists::Leopard::Client.new(client: Object.new, reply_watcher: fake_reply_watcher('RAW')).use(strict_codec)

    assert_equal 'decoded:RAW', client.fetch_reply('orders.get', 'msg-1').value!.data
  end

  private

  def run_client_json_roundtrip
    sent = {}
    req = Rubyists::Leopard::Client::Request.new(subject: 's', payload: { v: 1 }, headers: {})
    ok = Rubyists::Leopard::JsonMiddleware.new(capture_ok_app(sent)).call(req)
    err = Rubyists::Leopard::JsonMiddleware.new(->(_) { Failure(build_error('{"field":"v"}')) }).call(req)
    [sent, ok, err]
  end

  def capture_ok_app(sent)
    lambda do |req|
      sent[:payload] = req.payload
      sent[:headers] = req.headers.dup
      Success(build_response('{"ok":true}'))
    end
  end

  def build_response(body) = Rubyists::Leopard::Client::Response.new(data: body, headers: { 'Content-Type' => 'application/json' })

  def build_error(body) = Rubyists::Leopard::Client::ErrorResponse.new(code: '422', description: 'bad', data: body, headers: {})

  def recording_logger
    warnings = []
    logger = Object.new.tap { |l| l.define_singleton_method(:warn) { |msg| warnings << msg } }
    [warnings, logger]
  end

  def fake_reply_watcher(body)
    res = build_response(body)
    Object.new.tap do |w|
      w.define_singleton_method(:client_id) { 'cli-1' }
      w.define_singleton_method(:fetch) { |**| Dry::Monads::Result::Success.new(res) }
    end
  end
end
