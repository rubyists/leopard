# frozen_string_literal: true

require_relative '../helper'
require Rubyists::Leopard.libroot / 'leopard/nats_request_reply_callbacks'
require 'dry/monads'

class NatsRequestReplyCallbacksTest < Minitest::Test
  def setup
    @logger = Minitest::Mock.new
    @callbacks = Rubyists::Leopard::NatsRequestReplyCallbacks.new(logger: @logger).callbacks
  end

  def test_success_responds_with_value
    wrapper = Minitest::Mock.new
    wrapper.expect(:respond, nil, ['ok'])

    @callbacks[:on_success].call(wrapper, Dry::Monads::Result::Success.new('ok'))

    wrapper.verify
  end

  def test_failure_logs_and_responds_with_error
    wrapper = Minitest::Mock.new
    wrapper.expect(:respond_with_error, nil, ['fail'])
    @logger.expect(:error, nil, ['Error processing message: ', 'fail'])

    @callbacks[:on_failure].call(wrapper, Dry::Monads::Result::Failure.new('fail'))

    wrapper.verify
    @logger.verify
  end

  def test_failure_uses_injected_log_policy_and_responds_with_error
    policy = Minitest::Mock.new
    wrapper = Minitest::Mock.new
    policy.expect(:call, nil, ['fail'])
    wrapper.expect(:respond_with_error, nil, ['fail'])

    callbacks = Rubyists::Leopard::NatsRequestReplyCallbacks.new(logger: @logger, failure_log_policy: policy).callbacks
    callbacks[:on_failure].call(wrapper, Dry::Monads::Result::Failure.new('fail'))

    policy.verify
    wrapper.verify
  end

  def test_error_responds_with_error
    error = RuntimeError.new('boom')
    wrapper = Minitest::Mock.new
    wrapper.expect(:respond_with_error, nil, [error])

    @callbacks[:on_error].call(wrapper, error)

    wrapper.verify
  end

  def test_hash_failure_normalizes_error_and_description_for_service_error_wrapper
    wrapper = Minitest::Mock.new
    failure = { code: '400', error: 'malformed frame', terminal: true }
    wrapper.expect(:respond_with_error, nil, [{ code: '400', description: 'malformed frame', data: '' }])
    @logger.expect(:error, nil, ['Error processing message: ', failure])

    @callbacks[:on_failure].call(wrapper, Dry::Monads::Result::Failure.new(failure))

    wrapper.verify
    @logger.verify
  end
end
