# lib/onetime/cli/email/test_command.rb
#
# frozen_string_literal: true

# CLI command for sending a test email to verify delivery connectivity.
#
# Usage:
#   ots email test --to user@example.com
#   ots email test --to user@example.com --dry-run
#   ots email test --to user@example.com --format json
#   ots email test --to user@example.com --enqueue
#
# Sends by default (no --execute flag needed). Use --dry-run to preview.
# Bypasses templates — sends a plain-text diagnostic email directly.
#
# With --enqueue, sends via the background worker queue instead of direct
# delivery. Tests that RabbitMQ is running and workers are processing messages.

require 'json'
require 'socket'
require 'onetime/operations/email/send_test'
require 'onetime/utils/email_format'

module Onetime
  module CLI
    module Email
      class TestCommand < Command
        desc 'Send a test email to verify delivery connectivity'

        # Audit actor sentinel for CLI-initiated sends (matches the customer /
        # session / DLQ CLI convention). The extracted op records one audit event
        # per successful real send, attributed to this sentinel on the shell path.
        CLI_ACTOR = 'cli'

        option :to,
          type: :string,
          required: true,
          desc: 'Recipient email address'

        option :dry_run,
          type: :boolean,
          default: false,
          desc: 'Show what would be sent without sending'

        option :format,
          type: :string,
          default: 'text',
          aliases: ['f'],
          desc: 'Output format: text or json'

        option :enqueue,
          type: :boolean,
          default: false,
          desc: 'Enqueue via background worker instead of direct send'

        def call(to:, dry_run: false, format: 'text', enqueue: false, **)
          boot_application!

          unless Onetime::Utils::EmailFormat.single_recipient?(to)
            warn 'Error: Recipient must be a single mailbox'
            exit 1
          end

          # Build the exact diagnostic email through the extracted op — the SINGLE
          # implementation shared with the colonel API (ticket #44). The op owns
          # the brand-aware subject/body + provider/host probe; this command keeps
          # its own output + timing + exit-code behaviour byte-for-byte.
          diagnostic = Onetime::Operations::Email::SendTest.build(to: to)
          email      = {
            to: diagnostic.to,
            from: diagnostic.from,
            subject: diagnostic.subject,
            text_body: diagnostic.text_body,
          }

          if format == 'json'
            output_json(email, diagnostic.provider, diagnostic.host, dry_run, enqueue: enqueue)
          else
            output_text(email, diagnostic.provider, diagnostic.host, dry_run, enqueue: enqueue)
          end

          return if dry_run

          if enqueue
            enqueue!(to)
          else
            deliver!(to)
          end
        rescue StandardError => ex
          warn "Error: #{ex.message}"
          exit 1
        end

        private

        # Route the actual send through the op (which records the audit event on
        # success); keep the CLI's timing + status output identical. The op raises
        # the same delivery exceptions the inline call did, so this rescue is
        # unchanged behaviourally.
        def deliver!(to)
          start   = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          result  = Onetime::Operations::Email::SendTest.new(
            to: to, actor: CLI_ACTOR, dry_run: false, enqueue: false,
          ).call
          elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - start

          puts
          if result.status == :logged
            puts format('Status:    LOGGED (%.2fs)', elapsed)
            puts 'The message was written to the log, not mailed.'
          else
            puts format('Status:    SENT (%.2fs)', elapsed)
          end
        rescue StandardError => ex
          elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - start
          $stderr.puts
          warn format('Status:    FAILED (%.2fs)', elapsed)
          warn "Error:     #{ex.message}"
          exit 1
        end

        def enqueue!(to)
          start   = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          result  = Onetime::Operations::Email::SendTest.new(
            to: to, actor: CLI_ACTOR, dry_run: false, enqueue: true,
          ).call
          elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - start

          puts
          if result.status == :enqueued
            puts format('Status:    ENQUEUED (%.2fs)', elapsed)
            puts 'Queue:     email.message.send'
            puts
            puts 'Check worker logs for delivery confirmation.'
          else
            # Fallback used (jobs disabled), message was sent synchronously
            puts format('Status:    SENT SYNC (%.2fs) - jobs disabled', elapsed)
          end
        rescue Onetime::Mail::DeliveryError => ex
          elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - start
          $stderr.puts
          warn format('Status:    FAILED (%.2fs)', elapsed)
          warn "Error:     #{ex.message}"
          warn
          warn 'Ensure RabbitMQ is running and bin/ots worker is active.'
          exit 1
        rescue StandardError => ex
          elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - start
          $stderr.puts
          warn format('Status:    FAILED (%.2fs)', elapsed)
          warn "Error:     #{ex.message}"
          exit 1
        end

        def output_text(email, provider, hostname, dry_run, enqueue: false)
          puts format('Provider:  %s', provider)
          puts format('Host:      %s', hostname)
          puts format('To:        %s', email[:to])
          puts format('From:      %s', email[:from])
          puts format('Subject:   %s', email[:subject])
          puts
          puts "\u2500\u2500 Body \u2500\u2500"
          puts email[:text_body]
          puts
          if dry_run
            mode = enqueue ? 'DRY RUN (would enqueue to worker)' : 'DRY RUN (omit --dry-run to send)'
            puts "Mode: #{mode}"
          elsif enqueue
            puts 'Mode: ENQUEUE (via background worker)'
          end
        end

        def output_json(email, provider, hostname, dry_run, enqueue: false)
          mode = if dry_run
            enqueue ? 'dry_run_enqueue' : 'dry_run'
          else
            enqueue ? 'enqueue' : 'live'
          end

          result = {
            provider: provider,
            host: hostname,
            to: email[:to],
            from: email[:from],
            subject: email[:subject],
            text_body: email[:text_body],
            mode: mode,
          }
          puts JSON.pretty_generate(result)
        end
      end
    end

    register 'email test', Email::TestCommand
  end
end
