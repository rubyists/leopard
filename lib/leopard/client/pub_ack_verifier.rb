# frozen_string_literal: true

require_relative 'wire'

module Rubyists
  module Leopard
    class Client
      # Finalizes JetStream `PubAck` responses, verifying stream-scoped duplicates against cross-subject collisions.
      module PubAckVerifier
        module_function

        # Returns `Success(Response)` for fresh publishes and verified same-subject duplicates, or `Failure` on
        # cross-subject deduplication collisions or unverifiable deleted duplicates in multi-subject streams.
        #
        # @param client [Object] Connected `NATS::Client`.
        # @param request [Request] Outbound client request.
        # @param ack [NATS::JetStream::PubAck] Confirmed publish ack.
        #
        # @return [Dry::Monads::Result]
        def finalize(client, request, ack)
          js = duplicate_jetstream(client, ack)
          js ? verify_duplicate(js, request, ack) : Wire.pub_ack_success(request, ack)
        end

        # Returns the JetStream client when `ack` is a duplicate that can be verified via `get_msg`, or `nil`.
        #
        # @param client [Object] Connected `NATS::Client`.
        # @param ack [NATS::JetStream::PubAck] Confirmed publish ack.
        #
        # @return [Object, nil]
        def duplicate_jetstream(client, ack)
          return nil unless ack.duplicate == true && ack.stream && ack.seq && client.respond_to?(:jetstream)

          js = client.jetstream
          js.respond_to?(:get_msg) ? js : nil
        end

        # Verifies that the original stored message for a duplicate `PubAck` belongs to `request.subject`.
        #
        # When the original message is no longer retained (e.g. acknowledged and removed from a WorkQueue stream),
        # only a strictly single-subject stream can prove the duplicate belonged to `request.subject`;
        # multi-subject streams fail closed with `:duplicate_subject_unverified`.
        #
        # @param jetstream [Object] `NATS::JetStream` client.
        # @param request [Request] Outbound client request.
        # @param ack [NATS::JetStream::PubAck] Duplicate publish ack.
        #
        # @return [Dry::Monads::Result]
        def verify_duplicate(jetstream, request, ack)
          orig = jetstream.get_msg(ack.stream, seq: ack.seq)&.subject
          return Wire.pub_ack_success(request, ack) if orig == request.subject
          return mismatch_failure(request, ack, orig) if orig

          verify_deleted_duplicate(jetstream, request, ack)
        rescue NATS::Error
          verify_deleted_duplicate(jetstream, request, ack)
        end

        # Fails closed unless `ack.stream` captures exclusively `request.subject` with no sources or mirror.
        #
        # @param jetstream [Object] `NATS::JetStream` client.
        # @param request [Request] Outbound client request.
        # @param ack [NATS::JetStream::PubAck] Duplicate publish ack.
        #
        # @return [Dry::Monads::Result]
        def verify_deleted_duplicate(jetstream, request, ack)
          return Wire.pub_ack_success(request, ack) if single_subject_stream?(jetstream, ack.stream, request.subject)

          desc = "Nats-Msg-Id #{request.msg_id.inspect} was deduplicated against deleted seq #{ack.seq} " \
                 "in multi-subject stream #{ack.stream}"
          Wire.failure_response(request, code: :duplicate_subject_unverified, description: desc, raw: ack)
        end

        # Reports whether `stream` captures exclusively `subject` with no sources or mirror.
        #
        # @param jetstream [Object] `NATS::JetStream` client.
        # @param stream [String] JetStream stream name.
        # @param subject [String] Concrete published subject.
        #
        # @return [Boolean]
        def single_subject_stream?(jetstream, stream, subject)
          return false unless jetstream.respond_to?(:stream_info)

          cfg = jetstream.stream_info(stream)&.config
          cfg&.subjects == [subject] && Array(cfg.sources).empty? && cfg.mirror.nil?
        rescue NATS::Error
          false
        end

        # Builds a `:duplicate_subject_mismatch` failure when the retained message has a different subject.
        #
        # @param request [Request] Outbound client request.
        # @param ack [NATS::JetStream::PubAck] Duplicate publish ack.
        # @param orig [String] Original stored message subject.
        #
        # @return [Dry::Monads::Failure]
        def mismatch_failure(request, ack, orig)
          desc = "Nats-Msg-Id #{request.msg_id.inspect} was deduplicated against #{orig.inspect} in stream #{ack.stream} (seq #{ack.seq})"
          Wire.failure_response(request, code: :duplicate_subject_mismatch, description: desc, raw: ack)
        end
      end
    end
  end
end
