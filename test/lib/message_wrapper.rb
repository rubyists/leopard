# frozen_string_literal: true

require 'helper'
require 'leopard/message_wrapper'

class FakeMsg
  attr_reader :data, :responses, :error_args, :error_block_called_with
  attr_accessor :header

  def initialize(data, header = {})
    @data = data
    @header = header
    @responses = []
  end

  def respond(payload)
    @responses << [payload, header]
  end

  def respond_with_error(err)
    @error_args = [err]
    return unless block_given?

    yielded_error = {}
    yield yielded_error
    @error_block_called_with = yielded_error
  end
end

describe Rubyists::Leopard::MessageWrapper do # rubocop:disable Metrics/BlockLength
  let(:header) { { 'a' => 'b' } }
  let(:msg)    { FakeMsg.new('{"foo":1}', header) }
  let(:wrapper) { Rubyists::Leopard::MessageWrapper.new(msg) }

  it 'exposes the raw message' do
    assert_equal msg, wrapper.raw
  end

  it 'exposes raw message data directly without implicit JSON parsing' do
    assert_equal '{"foo":1}', wrapper.data
  end

  it 'provides headers as a hash' do
    assert_equal header, wrapper.headers
  end

  it 'allows codec middleware to replace decoded data' do
    wrapper.data = { 'foo' => 1 }

    assert_equal({ 'foo' => 1 }, wrapper.data)
  end

  it 'responds with a string payload as-is' do
    wrapper.respond('ok')

    assert_equal [['ok', nil]], msg.responses
    assert_equal header, msg.header
  end

  it 'sends only explicit reply headers' do
    wrapper.reply_headers['Content-Type'] = 'text/plain'
    wrapper.respond('ok')

    assert_equal [['ok', { 'Content-Type' => 'text/plain' }]], msg.responses
    assert_equal header, wrapper.headers
  end

  it 'raises TypeError when responding with an unencoded non-string payload' do
    assert_raises(TypeError) { wrapper.respond(foo: 2) }
  end

  it 'responds with error' do
    wrapper.respond_with_error('fail')

    assert_equal ['fail'], msg.error_args
  end

  it 'passes exception objects through when responding with error' do
    err = StandardError.new('broken')
    wrapper.respond_with_error(err)

    assert_equal [err], msg.error_args
  end

  it 'passes hash payloads through when responding with error' do
    err = { 'description' => 'broken', 'code' => 422 }
    wrapper.respond_with_error(err)

    assert_equal [err], msg.error_args
  end

  it 'forwards blocks when responding with error' do
    wrapper.respond_with_error(code: 422) { |error| error[:code] = 422 }

    assert_equal({ code: 422 }, msg.error_block_called_with)
  end

  it 'exposes Nats-Msg-Id via msg_id' do
    id_msg = FakeMsg.new('{"foo":1}', { 'Nats-Msg-Id' => 'order-123' })
    lower_msg = FakeMsg.new('{"foo":1}', { 'nats-msg-id' => 'order-456', 'leopard-reply-key' => 'k1' })
    lower_wrapper = Rubyists::Leopard::MessageWrapper.new(lower_msg)

    assert_equal 'order-123', Rubyists::Leopard::MessageWrapper.new(id_msg).msg_id
    assert_equal %w[order-456 k1], [lower_wrapper.msg_id, lower_wrapper.reply_key]
    assert_nil wrapper.msg_id
  end

  it 'exposes metadata for JetStream messages and returns nil otherwise' do
    meta = Struct.new(:num_delivered).new(1)
    js_msg = FakeMsg.new('{"foo":1}')
    js_msg.define_singleton_method(:metadata) { meta }

    assert_equal meta, Rubyists::Leopard::MessageWrapper.new(js_msg).metadata
    assert_nil wrapper.metadata
  end

  it 'returns nil metadata when raw raises NotJSMessage' do
    require 'nats/client'
    non_js = FakeMsg.new('{"foo":1}')
    non_js.define_singleton_method(:metadata) { raise NATS::JetStream::Error::NotJSMessage, 'not js' }

    assert_nil Rubyists::Leopard::MessageWrapper.new(non_js).metadata
  end

  it 'returns nil metadata for real non-JetStream NATS::Msg instances' do
    require 'nats/client'
    non_js = NATS::Msg.new(subject: 'orders.get', reply: '_INBOX.abc123', data: '{"id":1}')

    assert_nil Rubyists::Leopard::MessageWrapper.new(non_js).metadata
  end

  it 'exposes durable JetStream reply headers' do
    reply_msg = FakeMsg.new('{"foo":1}', {
      'Leopard-Reply-Key' => 'orders.charge.req-1',
      'Leopard-Reply-Bucket' => 'custom_replies',
      'Leopard-Reply-TTL' => '120',
      'Leopard-Notify-Subject' => '_INBOX.leopard.c1.t1',
    })
    wrapped = Rubyists::Leopard::MessageWrapper.new(reply_msg)

    assert_equal %w[orders.charge.req-1 custom_replies 120 _INBOX.leopard.c1.t1],
      [wrapped.reply_key, wrapped.reply_bucket, wrapped.reply_ttl, wrapped.notify_subject]
  end

  it 'skips JSON parsing for non-JSON Content-Type and allows middleware to replace data' do
    binary = "\x08\x96\x01\xFF".b
    proto_msg = FakeMsg.new(binary, { 'Content-Type' => 'application/x-protobuf' })
    wrapped = Rubyists::Leopard::MessageWrapper.new(proto_msg)

    assert_equal binary, wrapped.data
    wrapped.data = { decoded: true }

    assert_equal({ decoded: true }, wrapped.data)
  end
end
