# frozen_string_literal: true

require 'open3'
require 'rbconfig'
require_relative '../helper'
require Rubyists::Leopard.libroot / 'leopard/codec_middleware'
require Rubyists::Leopard.libroot / 'leopard/idempotency_middleware'
require Rubyists::Leopard.libroot / 'leopard/client'
require Rubyists::Leopard.libroot / 'leopard/nats_api_server'
require Rubyists::Leopard.libroot / 'leopard/message_wrapper'

class HeaderInspectingMiddleware < Rubyists::Leopard::Middleware
  def self.result_headers(env)
    return env.reply_headers if env.respond_to?(:reply_headers)

    env.is_a?(Hash) ? env : env.headers
  end

  def call(env)
    prior = header(env, 'X-Trace-Id')
    set_header(env, 'X-Trace-Id', options.fetch(:trace_id, 'trace-1'))
    removed = delete_header(env, 'X-Drop-Me')
    Success(prior:, removed:, next: @app.call(env).value!)
  end
end

class SampleCodecMiddleware < Rubyists::Leopard::CodecMiddleware
  def self.response_headers = %w[X-Sample-Schema Nats-Msg-Id]

  def call(env)
    return @app.call(env) unless content_type(env)&.include?(options[:media_type])
    return reject('malformed frame', data: { offset: 4 }) if env.raw.data == 'BAD'

    decode_and_encode(env)
  end

  private

  def decode_and_encode(env)
    set_content_type(env, options[:media_type])
    env.data = "#{options[:tag]}:#{env.raw.data}" if env.respond_to?(:data=)
    @app.call(env).fmap { |out| "#{options[:tag]}_out:#{out}" }
  end
end

class TransportHeaderRewriterMiddleware < Rubyists::Leopard::Middleware
  def call(env)
    set_header(env, 'nats-msg-id', header(env, 'Nats-Msg-Id') || 'ord-1')
    set_header(env, 'nats-expected-stream', 'ORDERS')
    set_header(env, 'leopard-reply-key', 'orders.charge.ord-1')
    @app.call(env)
  end
end

class DuckTypedCodecMiddleware
  def self.codec? = true
  def self.response_headers = %w[X-Duck-Schema]
  def initialize(app) = (@app = app)
  def call(env) = @app.call(env)
end

class ReplyWriteProbeMiddleware < Rubyists::Leopard::Middleware
  def call(env)
    set_header(env, 'Leopard-Tenant', 'acme')
    set_header(env, 'X-Debug', '1')
    deleted = delete_header(env, 'X-Debug')
    Success(deleted:, seen_after_set: header(env, 'Leopard-Tenant'), inner: @app.call(env).value!)
  end
end

class RequestReadProbeMiddleware < Rubyists::Leopard::Middleware
  def call(env) = Success(header(env, 'Leopard-Tenant'))
end

class PlainDuckMiddleware
  def initialize(app) = (@app = app)
  def call(env) = @app.call(env)
end

module MiddlewarePrototypeTestHelpers
  private

  def build_non_codec_stacks
    server = Class.new { include Rubyists::Leopard::NatsApiServer }
    server.use(Rubyists::Leopard::IdempotencyMiddleware)
    server.use(PlainDuckMiddleware)
    [server, Rubyists::Leopard::Client.new(client: Object.new).use(PlainDuckMiddleware)]
  end

  def codec_stack_flags(server, client)
    [server.middleware, client.middleware].map { |stack| Rubyists::Leopard::Middleware.codec_registered?(stack) }
  end

  def run_header_checks
    app = HeaderInspectingMiddleware.new(->(env) { Success(HeaderInspectingMiddleware.result_headers(env)) }, trace_id: 'new')
    outcomes = sample_header_envs.map { |env| app.call(env).value! }
    [outcomes.map { _1[:prior] }, outcomes.first(2).map { _1[:removed] }, outcomes.map { _1[:next] }]
  end

  def sample_header_envs
    [
      Rubyists::Leopard::MessageWrapper.new(Struct.new(:data, :header).new('{}', { 'x-trace-id' => 'old', 'x-drop-me' => 'gone' })),
      Rubyists::Leopard::Client::Request.new(subject: 's', headers: { 'X-TRACE-ID' => 'req-old', 'X-Drop-Me' => 'r' }),
      Rubyists::Leopard::Client::Response.new(data: {}, headers: { 'x-trace-id' => 'res-old' }),
      { 'x-trace-id' => 'h-old' },
    ]
  end
end

class MiddlewarePrototypeTest < Minitest::Test
  include Dry::Monads[:result]
  include MiddlewarePrototypeTestHelpers

  def test_codec_role_detection_covers_prototypes_and_duck_typed_classes
    mod = Rubyists::Leopard
    klasses = [mod::Middleware, mod::CodecMiddleware, mod::IdempotencyMiddleware, DuckTypedCodecMiddleware, PlainDuckMiddleware]
    roles = klasses.map { |k| mod::Middleware.codec_middleware?(k) }

    assert_equal [false, true, false, true, false], roles
    refute_predicate mod::Middleware.new(->(e) { e }), :codec?
    assert_predicate mod::CodecMiddleware.new(->(e) { e }), :codec?
  end

  def test_initialize_merges_positional_hash_and_keyword_options_and_validates_type
    mw = Rubyists::Leopard::Middleware.new(->(e) { Success(e) }, { a: 1, b: 2 }, b: 9, c: 3)

    assert_equal({ a: 1, b: 9, c: 3 }, mw.options)
    assert_equal Success(:ok), mw.call(:ok)
    assert_raises(ArgumentError) { Rubyists::Leopard::Middleware.new(->(e) { e }, 'not-a-hash') }
  end

  def test_case_insensitive_header_helpers_work_across_wrapper_request_response_and_hash
    priors, removed, updated = run_header_checks

    assert_equal %w[old req-old res-old h-old], priors
    assert_equal %w[gone r], removed
    assert_equal Array.new(4, { 'X-Trace-Id' => 'new' }), updated
  end

  def test_multiple_codec_middlewares_coexist_and_delegate_non_matching_frames
    raw = Struct.new(:data, :header).new('bytes', { 'content-type' => 'application/x-beta' })
    wrapper = Rubyists::Leopard::MessageWrapper.new(raw)
    beta = SampleCodecMiddleware.new(->(w) { Success(w.data) }, media_type: 'application/x-beta', tag: 'beta')
    alpha = SampleCodecMiddleware.new(beta, media_type: 'application/x-alpha', tag: 'alpha')

    result = alpha.call(wrapper)

    assert_equal [Success('beta_out:beta:bytes'), { 'Content-Type' => 'application/x-beta' }], [result, wrapper.reply_headers]
    assert_equal({ 'content-type' => 'application/x-beta' }, wrapper.headers)
  end

  def test_idempotency_middleware_inherits_from_middleware_and_standalone_require_works
    assert_operator Rubyists::Leopard::IdempotencyMiddleware, :<, Rubyists::Leopard::Middleware
    output, status = Open3.capture2(
      RbConfig.ruby, '-Ilib', '-rleopard/codec_middleware', '-e',
      'print [Rubyists::Leopard::Middleware.codec?, Rubyists::Leopard::CodecMiddleware.codec?].join(",")'
    )

    assert_predicate status, :success?
    assert_equal 'false,true', output
  end

  def test_set_header_preserves_canonical_casing_for_transport_headers
    raw = Struct.new(:data, :header).new('{}', { 'Nats-Msg-Id' => 'ord-42' })
    wrapper = Rubyists::Leopard::MessageWrapper.new(raw)
    TransportHeaderRewriterMiddleware.new(->(w) { Success(w) }).call(wrapper)

    assert_equal({ 'Nats-Msg-Id' => 'ord-42' }, wrapper.headers)
    assert_equal({ 'Nats-Msg-Id' => 'ord-42', 'Nats-Expected-Stream' => 'ORDERS',
                   'Leopard-Reply-Key' => 'orders.charge.ord-1' }, wrapper.reply_headers)
  end

  def test_codec_reject_returns_terminal_structured_failure
    raw = Struct.new(:data, :header).new('BAD', { 'Content-Type' => 'application/x-beta' })
    codec = SampleCodecMiddleware.new(->(_) { flunk 'handler must not run' }, media_type: 'application/x-beta', tag: 'beta')

    result = codec.call(Rubyists::Leopard::MessageWrapper.new(raw))

    assert_equal Failure(code: '400', description: 'malformed frame', terminal: true, data: { offset: 4 }), result
  end

  def test_codec_registered_scans_server_and_client_use_stacks
    server, client = build_non_codec_stacks

    assert_equal [false, false], codec_stack_flags(server, client)

    server.use(SampleCodecMiddleware, media_type: 'application/x-beta', tag: 'beta')
    client.use(DuckTypedCodecMiddleware)

    assert_equal [true, true], codec_stack_flags(server, client)
  end

  def test_exact_response_header_allowlist_rejects_unlisted_leopard_headers_and_collects_codec_declarations
    mw = Rubyists::Leopard::Middleware
    chain = DuckTypedCodecMiddleware.new(SampleCodecMiddleware.new(->(e) { e }, media_type: 'application/x-beta', tag: 'beta'))
    flags = %w[Content-Type Leopard-Proto-Type Leopard-Protobuf-Class Leopard-Tenant].map { |name| mw.safe_response_header?(name) }

    assert_equal [true, false, false, false], flags
    assert_equal %w[x-duck-schema x-sample-schema], mw.declared_response_headers([[DuckTypedCodecMiddleware], [SampleCodecMiddleware]])
    assert_equal %w[x-duck-schema x-sample-schema], mw.declared_response_headers(chain)
  end

  def test_server_wrapper_header_helper_split_between_request_and_reply_headers
    wrapper = Rubyists::Leopard::MessageWrapper.new(Struct.new(:data, :header).new('{}', { 'X-Req' => '1' }))
    outcome = ReplyWriteProbeMiddleware.new(RequestReadProbeMiddleware.new(->(_) { Success(:ok) })).call(wrapper).value!

    assert_equal({ deleted: nil, seen_after_set: nil, inner: nil }, outcome)
    assert_equal({ 'Leopard-Tenant' => 'acme', 'X-Debug' => '1' }, wrapper.reply_headers)
    assert_equal({ 'X-Req' => '1' }, wrapper.headers)
  end

  def test_non_hash_headers_logs_warning_and_returns_nil
    warnings = []
    fake_logger = Object.new.tap { |l| l.define_singleton_method(:warn) { |msg| warnings << msg } }
    env = Struct.new(:headers).new(['not-a-hash'])
    mw = HeaderInspectingMiddleware.new(->(e) { Success(e) })

    Rubyists::Leopard.stub(:logger, fake_logger) { mw.call(env) }

    assert_match(/Ignoring non-Hash headers \(Array\)/, warnings.first)
  end
end
