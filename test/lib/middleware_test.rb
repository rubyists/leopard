# frozen_string_literal: true

require 'open3'
require 'rbconfig'
require_relative '../helper'
require Rubyists::Leopard.libroot / 'leopard/codec_middleware'
require Rubyists::Leopard.libroot / 'leopard/idempotency_middleware'
require Rubyists::Leopard.libroot / 'leopard/client/request'
require Rubyists::Leopard.libroot / 'leopard/client/response'
require Rubyists::Leopard.libroot / 'leopard/message_wrapper'

class HeaderInspectingMiddleware < Rubyists::Leopard::Middleware
  def call(env)
    prior = header(env, 'X-Trace-Id')
    set_header(env, 'X-Trace-Id', options.fetch(:trace_id, 'trace-1'))
    removed = delete_header(env, 'X-Drop-Me')
    Success(prior:, removed:, next: @app.call(env).value!)
  end
end

class SampleCodecMiddleware < Rubyists::Leopard::CodecMiddleware
  def call(env)
    media = options[:media_type]
    return @app.call(env) unless content_type(env)&.include?(media)

    set_content_type(env, media)
    env.data = "#{options[:tag]}:#{env.raw.data}" if env.respond_to?(:data=)
    @app.call(env).fmap { |out| "#{options[:tag]}_out:#{out}" }
  end
end

class DuckTypedCodecMiddleware
  def self.codec? = true
  def initialize(app) = (@app = app)
  def call(env) = @app.call(env)
end

class PlainDuckMiddleware
  def initialize(app) = (@app = app)
  def call(env) = @app.call(env)
end

class MiddlewarePrototypeTest < Minitest::Test
  include Dry::Monads[:result]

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

    assert_equal [Success('beta_out:beta:bytes'), { 'Content-Type' => 'application/x-beta' }], [result, wrapper.headers]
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

  private

  def run_header_checks
    app = HeaderInspectingMiddleware.new(->(e) { Success(e.is_a?(Hash) ? e : e.headers) }, trace_id: 'new')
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
