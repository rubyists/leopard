#!/usr/bin/env ruby
# frozen_string_literal: true

require_relative '../lib/leopard'

# Example Leopard client deriving :jetstream vs :service_api automatically per subject.
class TracingMiddleware
  # Initializes the tracing middleware.
  #
  # @param app [#call] Next client middleware or dispatcher.
  #
  # @return [void]
  def initialize(app)
    @app = app
  end

  # Attaches a correlation header before dispatching the outbound request.
  #
  # @param request [Rubyists::Leopard::Client::Request] Outbound client request.
  #
  # @return [Dry::Monads::Result]
  def call(request)
    request.headers['X-Trace-Id'] ||= SecureRandom.hex(8)
    @app.call(request)
  end
end

if __FILE__ == $PROGRAM_NAME
  SemanticLogger.default_level = :info
  SemanticLogger.add_appender(io: $stdout, formatter: :color)

  Rubyists::Leopard::Client.connect(nats_url: 'nats://localhost:4222', retries: 2) do |client|
    client.use TracingMiddleware

    case client.call('events.created', { hello: 'leopard' }, msg_id: 'demo-event-1')
    in Dry::Monads::Success(response)
      puts "Delivered via #{response.transport}: #{response.data.inspect}"
    in Dry::Monads::Failure(error)
      warn "Call failed (#{error.code}): #{error.description}"
    end
  end
end
