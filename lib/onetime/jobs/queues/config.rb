# lib/onetime/jobs/queues/config.rb
#
# frozen_string_literal: true

module Onetime
  module Jobs
    # Queue topology and configuration for RabbitMQ
    #
    # Queue Naming Convention (Erlang/Elixir style)
    # Pattern: {domain}.{entity}.{action}
    #
    # - domain: Business area (email, webhooks, billing, notifications, system)
    # - entity: What's being processed (message, payload, event, alert)
    # - action: Operation verb (send, deliver, process, schedule)
    #
    # Dead Letter: dlx.{domain}.{entity} → dlq.{domain}.{entity}
    #
    # Phase 1 uses Direct exchanges for named queues. Topic exchanges will be
    # introduced only when multiple distinct services need to subscribe to the
    # same message for different purposes.
    #
    # Each queue includes:
    # - durable: true/false - survives RabbitMQ restart
    # - auto_delete: true/false - deleted when last consumer disconnects
    # - arguments: AMQP queue arguments like dead-letter exchanges and TTL
    #
    # IMPORTANT: All queue options MUST be explicit. Do not rely on defaults
    # because different code paths (Puma, workers, CLI) may have different
    # defaults. Kicks/Sneakers deprecated option mapping does NOT handle
    # auto_delete, so workers MUST use queue_options: hash.
    #
    module QueueConfig
      EMAIL_DELIVERY_QUEUE     = 'email.message.send'
      MAILKUBE_COOLDOWN_QUEUES = [15, 30, 60, 600, 3600].to_h do |seconds|
        [seconds, "email.message.cooldown.#{seconds}s"]
      end.freeze

      QUEUES = {
        EMAIL_DELIVERY_QUEUE => {
          durable: true,
          auto_delete: false,
          arguments: { 'x-dead-letter-exchange' => 'dlx.email.message' },
        },
        # Equal message lifetimes within each queue keep a long cooldown
        # from blocking a shorter one. Expiry routes back to delivery.
        **MAILKUBE_COOLDOWN_QUEUES.to_h do |seconds, name|
          [name, {
            durable: true,
            auto_delete: false,
            arguments: {
              'x-queue-type' => 'quorum',
              'x-message-ttl' => seconds * 1000,
              'x-dead-letter-exchange' => '',
              'x-dead-letter-routing-key' => EMAIL_DELIVERY_QUEUE,
              'x-dead-letter-strategy' => 'at-least-once',
              'x-overflow' => 'reject-publish',
            },
          }]
        end,
        # email.message.schedule (same DLX, x-message-ttl 24h) is retired. No
        # worker ever consumed it, so every message published to it expired
        # into dlq.email.message. A broker that declared it keeps the durable
        # queue until an operator deletes it: maintenance.md, "Retired queues".
        'notifications.alert.push' => {
          durable: true,
          auto_delete: false,
          arguments: { 'x-dead-letter-exchange' => 'dlx.notifications.alert' },
        },
        'webhooks.payload.deliver' => {
          durable: true,
          auto_delete: false,
          arguments: { 'x-dead-letter-exchange' => 'dlx.webhooks.payload' },
        },
        'billing.event.process' => {
          durable: true,
          auto_delete: false,
          arguments: { 'x-dead-letter-exchange' => 'dlx.billing.event' },
        },
        'domain.validation.check' => {
          durable: true,
          auto_delete: false,
          arguments: { 'x-dead-letter-exchange' => 'dlx.domain.validation' },
        },
        'domain.dns.check' => {
          durable: true,
          auto_delete: false,
          arguments: { 'x-dead-letter-exchange' => 'dlx.domain.validation' },
        },
        'domain.favicon.fetch' => {
          durable: true,
          auto_delete: false,
          arguments: { 'x-dead-letter-exchange' => 'dlx.domain.favicon' },
        },
        'migration.customer.batch' => {
          durable: true,
          auto_delete: false,
          arguments: { 'x-dead-letter-exchange' => 'dlx.migration.customer' },
        },
        'session.revoke.sweep' => {
          durable: true,
          auto_delete: false,
          arguments: { 'x-dead-letter-exchange' => 'dlx.session.revoke' },
        },
        'system.transient' => {
          durable: false,
          auto_delete: true,
          arguments: {
            'x-message-ttl' => 300_000, # 5 minutes in milliseconds
          },
        },
      }.freeze

      # Dead letter exchange and queue configuration
      # These must be declared BEFORE the main queues that reference them
      #
      # DLQ TTL (7 days) prevents unbounded growth from unmonitored failures.
      # Messages older than this are dropped. Use `ots queue dlq replay`
      # to reprocess messages before they expire.
      DLQ_MESSAGE_TTL = 604_800_000 # 7 days in milliseconds

      DEAD_LETTER_CONFIG = {
        'dlx.email.message' => {
          queue: 'dlq.email.message',
          arguments: {},
        },
        'dlx.notifications.alert' => {
          queue: 'dlq.notifications.alert',
          arguments: {},
        },
        'dlx.webhooks.payload' => {
          queue: 'dlq.webhooks.payload',
          arguments: {},
        },
        'dlx.billing.event' => {
          queue: 'dlq.billing.event',
          arguments: {},
        },
        'dlx.domain.validation' => {
          queue: 'dlq.domain.validation',
          arguments: {},
        },
        'dlx.domain.favicon' => {
          queue: 'dlq.domain.favicon',
          arguments: {},
        },
        'dlx.migration.customer' => {
          queue: 'dlq.migration.customer',
          arguments: {},
        },
        'dlx.session.revoke' => {
          queue: 'dlq.session.revoke',
          arguments: {},
        },
      }.freeze

      DLQ_POLICIES = [
        {
          name: 'dlq-ttl',
          pattern: '^dlq\.',
          definition: { 'message-ttl' => DLQ_MESSAGE_TTL },
          apply_to: 'queues',
          priority: 0,
        },
      ].freeze

      # TTL for processed message idempotency keys (1 hour)
      IDEMPOTENCY_TTL = 3600

      # TTL of a worker's processing lease (BaseWorker#claim_processing_lease)
      # while its job is in flight. A worker killed mid-delivery (SIGKILL,
      # OOM) runs no rescue and cannot release its claim; the broker
      # redelivers at once, and under a one-hour claim that redelivery was
      # acked as a duplicate, so the mail or event was lost without reaching
      # the DLQ. The redelivery takes over the lease it finds, up to
      # BaseWorker::MAX_LEASE_TAKEOVERS times. This TTL bounds how long a
      # lease that no worker completes stays; a copy of the message not
      # flagged redelivered is skipped behind it. The publisher gives every
      # message a new id (Publisher#publish), so such a copy only comes from
      # a republish under the original id. The lease is long enough for
      # the worst inline delivery (three retries, a Mailkube Retry-After up
      # to MAILKUBE_MAX_INLINE_RETRY_AFTER, SMTP timeouts) and is replaced by
      # the done marker, with IDEMPOTENCY_TTL, once the work returns
      # (BaseWorker#complete_processing_claim).
      PROCESSING_LEASE_TTL = 600

      # Datastore key of the idempotency claim a worker takes on a message
      # id. The only definition of the key: the workers claim and release
      # through it (BaseWorker), and the DLQ replay operation releases
      # through it before it republishes a message.
      #
      # @param message_id [String] AMQP message id
      # @return [String]
      def self.processing_claim_key(message_id)
        "job:processed:#{message_id}"
      end

      # Seconds the record of a refused lease takeover is kept: an hour
      # longer than a DLQ keeps a message (DLQ_MESSAGE_TTL), so the record
      # is there for as long as the message it describes. An operator
      # replay that puts the message back in the DLQ starts both again
      # (Operations::Dlq::Replay#restore_returned).
      LEASE_REFUSAL_TTL = (DLQ_MESSAGE_TTL / 1000) + 3600

      # Datastore key that records a message refused at the lease takeover
      # limit (BaseWorker#claim_processing_lease). The refused delivery was
      # rejected to the DLQ without running, which the message in the DLQ
      # does not show: its x-death headers read like those of any rejected
      # message. DlqEmailConsumerJob reads the record to keep such a message
      # instead of discarding it, and the DLQ replay operation deletes it
      # once the replay is committed.
      #
      # @param message_id [String] AMQP message id
      # @return [String]
      def self.lease_refusal_key(message_id)
        "job:lease_refused:#{message_id}"
      end

      # Schema versioning constants
      CURRENT_SCHEMA_VERSION = 1

      # Message format versions
      module Versions
        V1 = 1
      end

      # TLS configuration for amqps:// connections
      #
      # Returns a hash of TLS options suitable for merging into Bunny or Sneakers config.
      # Managed services (Northflank, CloudAMQP) provide valid certificates that work
      # with system CA bundle - no custom certs needed.
      #
      # ENV reads are intentional here: TLS settings are deployment-specific and often
      # need override without config file changes (e.g., disable verify_peer in dev).
      #
      # Environment variables:
      # - RABBITMQ_VERIFY_PEER: defaults ON. Accepts any token in
      #   Utils::Strings::TRUTHY_VALUES/FALSEY_VALUES (case-insensitive,
      #   whitespace-tolerant); set a falsey token to disable for local dev.
      #   An unrecognized value raises at boot rather than silently disabling
      #   certificate verification (ADR-033/ADR-037).
      # - RABBITMQ_CA_CERTIFICATES: Optional path to custom CA cert file
      #
      # @param url [String, nil] RabbitMQ connection URL
      # @return [Hash] TLS options hash (empty if URL is not amqps://)
      # @raise [Onetime::ConfigError] if RABBITMQ_VERIFY_PEER is set to an
      #   unrecognized token (only reached for amqps:// URLs)
      #
      # @example
      #   config.merge!(QueueConfig.tls_options(amqp_url))
      #
      def self.tls_options(url)
        return {} unless url.to_s.start_with?('amqps://')

        options = {
          tls: true,
          verify_peer: Onetime::Utils::Strings.strict_bool!(
            'RABBITMQ_VERIFY_PEER', ENV.fetch('RABBITMQ_VERIFY_PEER', nil), default: true
          ),
        }

        ca_certs_path                 = ENV.fetch('RABBITMQ_CA_CERTIFICATES', nil)
        options[:tls_ca_certificates] = [ca_certs_path] if ca_certs_path

        options
      end
    end
  end
end
