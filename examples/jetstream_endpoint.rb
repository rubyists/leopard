#!/usr/bin/env ruby
# frozen_string_literal: true

require_relative '../lib/leopard/nats_api_server'

# Example JetStream worker using top-level transport DSL with ack_sync and lease heartbeating.
class EventConsumer
  include Rubyists::Leopard::NatsApiServer

  config.logger = SemanticLogger[:EventConsumer]

  transport :jetstream,
    batch: 1,
    fetch_timeout: 1,
    ack_sync_timeout: 5,
    consumer: {
      ack_wait: 30,
      max_deliver: 5,
    }

  endpoint(
    :events,
    subject: 'events.created',
    durable: 'events-created-worker',
    nak_delay: 2,
  ) do |msg|
    logger.info 'Processing event', data: msg.data, msg_id: msg.msg_id
    Success(msg.data)
  rescue StandardError => e
    Failure(error: e.message, data: msg.data)
  end
end

if __FILE__ == $PROGRAM_NAME
  SemanticLogger.default_level = :info
  SemanticLogger.add_signal_handler
  SemanticLogger.add_appender(io: $stdout, formatter: :color)
  EventConsumer.run(
    nats_url: 'nats://localhost:4222',
    instances: ENV.fetch('EVENT_CONSUMER_INSTANCES', '1').to_i,
  )
end
