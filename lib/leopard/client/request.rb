# frozen_string_literal: true

module Rubyists
  module Leopard
    class Client
      # Outbound call context passed through client middleware and terminal transport adapters.
      Request = Struct.new(
        :subject,
        :payload,
        :headers,
        :transport,
        :msg_id,
        :timeout,
        :options,
        keyword_init: true,
      )
    end
  end
end
