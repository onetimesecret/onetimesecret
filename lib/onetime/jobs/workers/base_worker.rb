# lib/onetime/jobs/workers/base_worker.rb
#
# frozen_string_literal: true

require 'sneakers'
require 'json'
require_relative '../../utils/retry_helper'
require_relative '../trace_propagation'
require_relative '../queues/config'
require_relative 'envelope'

module Onetime
  module Jobs
    module Workers
      # Base module for RabbitMQ workers (using Kicks gem)
      #
      # Provides common functionality for all workers:
      # - Logging via SemanticLogger (named 'Workers')
      # - Message schema validation
      # - Retry logic with exponential backoff
      # - Dead letter queue handling
      # - Idempotency claims keyed by message id
      #
      # Kicks runs work_with_params on a thread pool against ONE worker
      # instance, so nothing about a message is kept on the worker. Each
      # invocation builds an Envelope from its delivery info and properties
      # and passes it (or a value read from it, such as the message id) to
      # the helpers that need it.
      #
      # Kicks settles a message from the value work_with_params returns, so
      # every path ends in ack!, reject! or requeue!.
      #
      # ## Idempotency key
      #
      # A worker takes a claim on the message id before the work, under
      # QueueConfig.processing_claim_key. There are two kinds:
      #
      # - claim_for_processing: a compatibility flat claim ('1',
      #   IDEMPOTENCY_TTL). A broker redelivery that finds it is acked as a
      #   duplicate, so a worker killed mid-job cannot recover that job.
      # - claim_processing_lease: a lease (CLAIM_PROCESSING,
      #   PROCESSING_LEASE_TTL), replaced by CLAIM_DONE with IDEMPOTENCY_TTL
      #   once the work returns (complete_processing_claim). A redelivery
      #   that finds a lease takes it over and works the message again: the
      #   earlier delivery was never settled, so its worker died or lost its
      #   connection. After MAX_LEASE_TAKEOVERS takeovers a redelivery is
      #   rejected to the DLQ instead. CLAIM_DONE, or any other value, is a
      #   duplicate.
      #
      # Example:
      #   class MyWorker
      #     include Sneakers::Worker
      #     include Onetime::Jobs::Workers::BaseWorker
      #
      #     from_queue 'my.queue', ack: true, threads: 4
      #
      #     def work_with_params(msg, delivery_info, metadata)
      #       envelope = Envelope.new(delivery_info, metadata)
      #
      #       with_trace_context(envelope) do
      #         data = decode_message(msg, envelope)
      #         return reject! unless data
      #
      #         unless claim_processing_lease(envelope.message_id, redelivered: envelope.redelivered?)
      #           log_info "Skipping duplicate message: #{envelope.message_id}"
      #           return ack!
      #         end
      #         # ... do work ...
      #         complete_processing_claim(envelope.message_id)
      #         ack!
      #       end
      #     end
      #   end
      #
      module BaseWorker
        # Claim value while a worker is on the message (claim_processing_lease).
        # After a takeover the value carries the takeover count:
        # "processing:1", "processing:2", ...
        CLAIM_PROCESSING = 'processing'

        # Claim value once the work on the message returned
        # (complete_processing_claim).
        CLAIM_DONE = 'done'

        # Takeovers of one message's lease before a redelivery is refused.
        # Work queues have no delivery limit, so a message that kills its
        # worker every time (out of memory on that payload, say) would
        # otherwise be redelivered and taken over without end.
        MAX_LEASE_TAKEOVERS = 3

        # Raised by claim_processing_lease when a redelivery would take over
        # the lease more than MAX_LEASE_TAKEOVERS times. A StandardError, so
        # each worker's existing rescue rejects the message to its DLQ
        # without running the job.
        class LeaseTakeoverLimitReached < StandardError; end

        # Keys: the claim key, the refusal record
        # (QueueConfig.lease_refusal_key). ARGV: CLAIM_PROCESSING,
        # PROCESSING_LEASE_TTL, MAX_LEASE_TAKEOVERS, LEASE_REFUSAL_TTL.
        #
        # Returns 1 after taking the lease when there is no claim. Returns 2
        # after taking over a lease an unsettled delivery left behind
        # (CLAIM_PROCESSING, or CLAIM_PROCESSING:<count>), storing the
        # takeover count in the value. Returns 3 when the lease was already
        # taken over MAX_LEASE_TAKEOVERS times: the claim is left as it is
        # and the refusal is recorded, in the same script, so a refused
        # message always has its record. Any other
        # value (CLAIM_DONE, a flat claim, the email worker's cooldown, a
        # count that is not a run of digits) is left as it is (returns 0).
        # The count is matched as digits, not read with tonumber, which
        # accepts 1.5, -5, 0x10 and nan. One script, so a worker that completes
        # the claim between the read and the write is never overwritten and
        # two redeliveries cannot both count the same takeover.
        TAKE_LEASE_ON_REDELIVERY_LUA = <<~LUA
          local current = redis.call('GET', KEYS[1])
          if current == false then
            redis.call('SET', KEYS[1], ARGV[1], 'EX', ARGV[2])
            return 1
          end
          local count = nil
          if current == ARGV[1] then
            count = 0
          else
            local prefix = ARGV[1] .. ':'
            if string.sub(current, 1, #prefix) == prefix then
              local digits = string.match(string.sub(current, #prefix + 1), '^%d+$')
              if digits then count = tonumber(digits) end
            end
          end
          if count == nil then return 0 end
          if count >= tonumber(ARGV[3]) then
            redis.call('SET', KEYS[2], '1', 'EX', ARGV[4])
            return 3
          end
          redis.call('SET', KEYS[1], ARGV[1] .. ':' .. (count + 1), 'EX', ARGV[2])
          return 2
        LUA

        def self.included(base)
          base.extend(ClassMethods)
          base.include(InstanceMethods)
        end

        module ClassMethods
          # Override to provide worker-specific configuration
          def worker_name
            name.split('::').last # can replace with familia refinement, config_name
          end

          # Override in workers that need boot-time validation of required
          # configuration (credentials, env vars, etc.). Called by WorkerCommand
          # before starting Sneakers. Default is a no-op.
          #
          # @raise [StandardError] if essentials are missing
          def check_essentials!
            # No-op by default
          end
        end

        module InstanceMethods
          # Continue Sentry trace from message headers and wrap processing.
          #
          # Links worker errors and performance data to the originating web
          # request in Sentry. Creates a new transaction if trace headers are
          # absent. Safe to call even if Sentry is not configured.
          #
          # @param envelope [Envelope] the envelope of the message being worked
          # @param name [String] Transaction name (default: "rabbitmq.WorkerClass")
          # @param op [String] Span operation (default: 'queue.process')
          # @yield Block to execute within the transaction
          # @return Result of the block
          def with_trace_context(envelope, name: nil, op: 'queue.process', &)
            transaction_name = name || "rabbitmq.#{worker_name}"

            Onetime::Jobs::TracePropagation.continue_trace(
              envelope.trace_headers,
              name: transaction_name,
              op: op,
              &
            )
          end

          # Parse a message payload and check its schema version. Does not
          # settle the message: Kicks settles from the value work_with_params
          # returns, so the caller rejects with `return reject! unless data`.
          # Every refusal is logged here.
          # @param msg [String] Raw message body
          # @param envelope [Envelope] the envelope of the message being worked
          # @return [Hash, nil] Parsed JSON object with symbol keys, or nil if
          #   the body is not JSON, is not a JSON object (null, array, string,
          #   number, boolean), or the schema version is unknown
          def decode_message(msg, envelope)
            message_id = envelope.message_id
            log_debug 'Parsing message', message_id: message_id, size: msg&.bytesize
            data       = JSON.parse(msg, symbolize_names: true)

            unless envelope.schema_version_known?
              log_error "Unknown schema version: #{envelope.schema_version}", message_id: message_id
              return nil
            end
            return data if data.is_a?(Hash)

            # Every worker reads its payload by key, so only an object is a
            # message. Anything else is refused here, once, for all of them.
            reason = data.nil? ? 'Message payload is null' : 'Message payload is not a JSON object'
            log_error reason, message_id: message_id
            nil
          rescue JSON::ParserError => ex
            log_error "Invalid JSON: #{ex.message}", message_id: message_id
            nil
          end

          # @return [SemanticLogger::Logger] Logger for worker operations
          def logger
            @logger ||= Onetime.get_logger('Workers')
          end

          # Logging helpers with structured data
          def log_info(message, **payload)
            logger.info message, worker: worker_name, **payload
          end

          def log_debug(message, **payload)
            logger.debug message, worker: worker_name, **payload
          end

          def log_error(message, error = nil, **payload)
            if error
              logger.error message,
                worker: worker_name,
                error: error.message,
                error_class: error.class.name,
                backtrace: error.backtrace&.first(5),
                **payload
            else
              logger.error message, worker: worker_name, **payload
            end
          end

          # Flush async log appender to ensure messages are written.
          # Call before reject!/ack! when debugging missing logs.
          def flush_logs
            SemanticLogger.flush if defined?(SemanticLogger)
          rescue StandardError
            # Don't let flush failures break message processing
          end

          def worker_name
            self.class.worker_name
          end

          # Override Kicks' verbose log_msg to produce cleaner output
          # Original includes Thread.current (ugly) and @queue.opts (verbose)
          def log_msg(msg)
            "[#{@id}][#{@queue.name}] #{msg}"
          end

          # Override Kicks' worker_trace to avoid escaped JSON from msg.inspect
          # Shows first 200 chars of payload for debugging without the noise
          def worker_trace(msg)
            # Skip the verbose "Working off:" messages at debug level
            return if msg.start_with?('Working off:') && !ENV['WORKER_TRACE_PAYLOAD']

            logger.debug(log_msg(msg))
          end

          # Retry logic with exponential backoff.
          #
          # Delegates to Onetime::Utils::RetryHelper with worker-specific logging.
          #
          # @param max_retries [Integer] Maximum retry attempts
          # @param base_delay [Float] Base delay in seconds
          # @param retriable [Proc, nil] Optional predicate to check if an error
          #   should be retried. Receives the exception; returns true to retry,
          #   false to re-raise immediately. Defaults to retrying all StandardError.
          #
          # @see Onetime::Utils::RetryHelper#with_retry
          #
          def with_retry(max_retries: 3, base_delay: 1.0, retriable: nil, retry_after: nil, &)
            Onetime::Utils::RetryHelper.with_retry(
              max_retries: max_retries,
              base_delay: base_delay,
              retriable: retriable,
              retry_after: retry_after,
              logger: logger,
              context: worker_name,
              &
            )
          end

          # A separate connection keeps publisher flow control from blocking
          # consumer acknowledgements. A fresh copy starts a new quorum
          # redelivery count. The caller settles the original after confirmation.
          def republish_with_confirmation(payload, envelope, routing_key:)
            publish_options    = opts.slice(:vhost, :heartbeat, :properties, :tls, :verify_peer, :tls_ca_certificates)
              .merge(automatically_recover: false, logger: Sneakers.logger).compact
            publish_connection = Bunny.new(opts.fetch(:amqp), publish_options)
            publish_connection.start

            publish_channel = publish_connection.create_channel
            publish_channel.confirm_select
            exchange        = publish_channel.default_exchange

            returned = false
            exchange.on_return do |*|
              returned = true
            end

            headers = envelope.headers&.reject do |name, _|
              name.start_with?('x-delivery-count', 'x-death', 'x-first-death', 'x-last-death')
            end
            exchange.publish(
              payload,
              routing_key: routing_key,
              mandatory: true,
              persistent: true,
              message_id: envelope.message_id,
              headers: headers,
            )
            publish_channel.wait_for_confirms && !returned
          rescue StandardError => ex
            log_error "Message republish failed: #{ex.class}", message_id: envelope.message_id
            false
          ensure
            begin
              publish_connection&.close
            rescue StandardError => ex
              log_error "Republish connection cleanup failed: #{ex.class}"
            end
          end

          # A simple predicate to be used as a read-only check only. Hot path
          # code should use claim_processing_lease. This is an idempotency check.
          #
          # @param msg_id [String] Message ID to check
          # @return [Boolean] true if already processed
          def already_processed?(msg_id)
            return false unless msg_id

            Familia.dbclient.exists?(Onetime::Jobs::QueueConfig.processing_claim_key(msg_id))
          end

          # Idempotency check: a compatibility flat claim for IDEMPOTENCY_TTL
          # (see the module comment). Workers use claim_processing_lease so
          # a broker redelivery can recover a job interrupted by a hard kill.
          # Returns true if this call successfully claimed the message
          # Returns false if already claimed by another worker
          def claim_for_processing(msg_id)
            return false unless msg_id

            ttl = Onetime::Jobs::QueueConfig::IDEMPOTENCY_TTL
            # Familia.dbclient.set returns true if SET NX succeeded, false if key existed
            Familia.dbclient.set(Onetime::Jobs::QueueConfig.processing_claim_key(msg_id), '1', nx: true, ex: ttl)
          end

          # Idempotency check that survives a worker killed mid-job: takes the
          # processing lease (CLAIM_PROCESSING, PROCESSING_LEASE_TTL) on a
          # message id. Call complete_processing_claim once the work returns.
          #
          # A first delivery takes the lease only when there is no claim
          # (SET NX). A delivery the broker marked redelivered also takes over
          # a processing lease it finds, whatever its age: the broker
          # redelivers a message only after the channel that had it closed
          # without settling it, so the worker that took the lease died or
          # lost its connection. A worker that is still running on a dropped
          # connection may finish too, and the message is then processed
          # twice (at-least-once). Any other value (CLAIM_DONE, a flat '1'
          # claim, the email worker's cooldown) means the message is not
          # worked here.
          #
          # The lease counts its takeovers. A redelivery that finds it taken
          # over MAX_LEASE_TAKEOVERS times already raises
          # LeaseTakeoverLimitReached, which the worker's rescue turns into a
          # reject! to the DLQ. The count is of unsettled deliveries of the
          # message, not of deliveries that killed the worker: when a process
          # dies, every message it was working on is redelivered and counted,
          # so a healthy message that shared a process with one that kills it
          # can reach the limit too, and should be replayed. A DLQ replay
          # releases the claim, so a replay starts the count again.
          #
          # A refusal is recorded under QueueConfig.lease_refusal_key for
          # LEASE_REFUSAL_TTL. The rejected message itself does not show
          # that it was never run; DlqEmailConsumerJob reads the record to
          # keep such an email in the DLQ instead of discarding it.
          #
          # Limits of the count:
          # - Each takeover sets the PROCESSING_LEASE_TTL again, and the count
          #   goes with the lease. A message whose worker dies more than that
          #   long after taking the lease is redelivered without limit.
          # - A worker killed before it takes the claim (while it decodes the
          #   payload) leaves nothing to count.
          # - complete_processing_claim and release_processing_claim do not
          #   check which worker has the lease. An email or session sweep
          #   worker still running on a dropped channel that then fails
          #   releases the key, and the count of the worker that took the
          #   message over starts again.
          #
          # Raises on a datastore error, like the other claim helpers.
          #
          # @param msg_id [String, nil] Message ID to claim
          # @param redelivered [Boolean, nil] Envelope#redelivered? of this
          #   delivery; nil (no delivery info) counts as a first delivery
          # @return [Boolean] true if this call now has the lease, false if
          #   the message is a duplicate or has no id
          # @raise [LeaseTakeoverLimitReached] when the redelivery is refused
          def claim_processing_lease(msg_id, redelivered:)
            return false unless msg_id

            config = Onetime::Jobs::QueueConfig
            key    = config.processing_claim_key(msg_id)
            lease  = config::PROCESSING_LEASE_TTL
            return Familia.dbclient.set(key, CLAIM_PROCESSING, nx: true, ex: lease) unless redelivered == true

            keys = [key, config.lease_refusal_key(msg_id)]
            argv = [CLAIM_PROCESSING, lease, MAX_LEASE_TAKEOVERS, config::LEASE_REFUSAL_TTL]
            case Familia.dbclient.eval(TAKE_LEASE_ON_REDELIVERY_LUA, keys: keys, argv: argv)
            when 1 then true
            when 2
              log_info 'Took over the processing lease of an unsettled delivery', message_id: msg_id
              true
            when 3
              refuse_lease_takeover(msg_id)
            else false
            end
          end

          # Logs and raises for a redelivery past MAX_LEASE_TAKEOVERS.
          def refuse_lease_takeover(msg_id)
            reason = "Processing lease already taken over #{MAX_LEASE_TAKEOVERS} times; " \
                     'rejecting the message to the DLQ without running it'
            log_error reason, message_id: msg_id
            raise LeaseTakeoverLimitReached, reason
          end

          # Mark the work on a message id as done: the lease becomes CLAIM_DONE
          # with IDEMPOTENCY_TTL, so a later copy of the message (a
          # redelivery after a lost ack, a publisher retry) is acked as a
          # duplicate instead of repeating the work.
          #
          # Call it once the work returned, before ack!. It never raises: the
          # work is done, and failing the message now would send it to the
          # DLQ for a replay that repeats it. On a datastore error the lease
          # stays until its TTL, and the error is logged.
          #
          # @param msg_id [String, nil] Message ID whose claim to complete
          # @return [Boolean] true when the claim was marked done
          def complete_processing_claim(msg_id)
            return false unless msg_id

            key = Onetime::Jobs::QueueConfig.processing_claim_key(msg_id)
            Familia.dbclient.set(key, CLAIM_DONE, ex: Onetime::Jobs::QueueConfig::IDEMPOTENCY_TTL)
            true
          rescue StandardError => ex
            log_error "Idempotency claim not marked done: #{ex.class}", message_id: msg_id
            false
          end

          # Release a previously-taken idempotency claim. A failure path that
          # wants the message processed again needs this BEFORE requeue!: the
          # broker redelivers under the same message_id, and within the claim
          # TTL the redelivery is silently ack'd as a duplicate no-op instead
          # of re-running. A message rejected to a DLQ does not need it to be
          # replayed: the operator replay (Onetime::Operations::Dlq::Replay)
          # and the automatic email replay (DlqEmailConsumerJob) release the
          # claim themselves before they republish. Only safe for workers
          # whose work is idempotent. A never-claimed msg_id is a harmless
          # no-op delete. Raises on a datastore error; rescue clauses use
          # release_processing_claim_safely.
          #
          # @param msg_id [String, nil] Message ID whose claim to release
          # @return [Boolean] true if a claim key was deleted
          def release_processing_claim(msg_id)
            return false unless msg_id

            Familia.dbclient.del(Onetime::Jobs::QueueConfig.processing_claim_key(msg_id)).positive?
          end

          # Release an idempotency claim from a failure path without raising.
          # Rescue clauses use this one: a datastore error while releasing is
          # logged and swallowed, so the worker still logs the original error
          # and settles the message with its own reject!/requeue!.
          #
          # The result says whether the claim is gone. A worker that requeues
          # needs true: a redelivery under a claim that is still held is
          # acked as a duplicate, so on false it rejects to the DLQ instead.
          #
          # Call it only when this invocation took the claim (track the result
          # of claim_processing_lease in a local). A claim this invocation did
          # not take belongs to another delivery of the same message id.
          #
          # @param msg_id [String, nil] Message ID whose claim to release
          # @return [Boolean] true when no claim is held any more (deleted
          #   now, or already gone); false when the datastore failed and the
          #   claim may still be held
          def release_processing_claim_safely(msg_id)
            release_processing_claim(msg_id)
            true
          rescue StandardError => ex
            log_error "Idempotency claim not released: #{ex.class}", message_id: msg_id
            false
          end
        end
      end
    end
  end
end
