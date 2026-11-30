# lib/onetime/cli/domains/strategy_command.rb
#
# frozen_string_literal: true

# Show, set or clear the validation strategy of individual custom domains
# (ADR-015). Thin CLI adapter over
# Onetime::Operations::Domains::SetValidationStrategy, which owns the rules,
# the write and the audit events. This command owns only CLI concerns.
#
# Usage:
#   bin/ots domains strategy example.com                       # show
#   bin/ots domains strategy a.example.com b.example.com       # show several
#   bin/ots domains strategy example.com --set caddy_on_demand # plan (dry run)
#   bin/ots domains strategy example.com --set caddy_on_demand --apply
#   bin/ots domains strategy example.com --clear --apply       # back to the install strategy
#   bin/ots domains strategy --file batch.txt --set approximated --apply
#
# DOMAIN accepts the display domain (preferred), the domain extid, or its
# objid. --file reads one domain per line; blank lines and lines starting
# with # are skipped.
#
# --set accepts approximated or caddy_on_demand (alias: caddy). passthrough is
# refused: it checks nothing, so per-domain it would switch ownership proof
# off for one name.
#
# A change writes only the strategy field. Run `bin/ots domains verify DOMAIN`
# afterwards to refresh the domain's status under its new strategy at once
# instead of waiting for the scheduled refresh.
#
# EXIT CODES: 0 when every domain was shown, planned, changed or already as
# requested. 1 when a domain was not found, a request was refused, or the
# options contradict each other. Domains before a refused one in a batch are
# still processed, and so are the ones after it.

require 'json'
require 'onetime/operations/domains/set_validation_strategy'
require_relative '../customers/shared'
require_relative 'shared'
require_relative '../write_gate'

module Onetime
  module CLI
    class DomainsStrategyCommand < Command
      include Customers::Shared
      include Domains::Shared
      include WriteGate

      REFUSAL_HINTS = {
        invalid_strategy: 'not a per-domain strategy; use approximated or caddy_on_demand',
        install_passthrough: 'the install strategy is passthrough, whose customer pages cannot verify a domain; ' \
                             'only --clear is allowed',
        unconfirmed: 'verified with no TXT pass on record; run `bin/ots domains verify` on its current ' \
                     'strategy first, or pass --allow-unconfirmed',
      }.freeze

      desc "Show, set or clear a domain's own validation strategy"

      argument :domains,
        type: :array,
        required: false,
        desc: 'Domains (display domain, extid, or objid)'

      option :set,
        type: :string,
        default: nil,
        desc: 'Strategy to set: approximated or caddy_on_demand'
      option :clear,
        type: :boolean,
        default: false,
        desc: "Remove the domain's own strategy (the install strategy applies again)"
      option :file,
        type: :string,
        default: nil,
        desc: 'Read domains from a file, one per line'
      option :allow_unconfirmed,
        type: :boolean,
        default: false,
        desc: 'Move a verified domain onto caddy_on_demand without a TXT pass on record'
      # -f is left out of the --apply aliases: beside --file it reads as
      # "file", and it would turn a dry run into a write.
      write_gate_options 'Write the change', aliases: APPLY_ALIASES - ['-f']
      option :json,
        type: :boolean,
        default: false,
        desc: 'Output as JSON'

      def call(domains: [], set: nil, clear: false, file: nil, allow_unconfirmed: false,
               apply: false, dry_run: false, json: false, **)
        boot_application!

        dry_run = dry_run_unless_applied(apply: apply, dry_run: dry_run, json: json)
        names   = domain_names(domains, file, json: json)
        writing = clear || !set.to_s.strip.empty?

        error_exit('--set and --clear are contradictory; pass one or neither', json: json) if clear && !set.to_s.strip.empty?
        error_exit('--apply needs --set or --clear', json: json) if apply && !writing

        rows = names.map do |name|
          writing ? change(name, clear ? nil : set, dry_run, allow_unconfirmed) : show(name)
        end

        json ? puts(JSON.pretty_generate(rows)) : output_text(rows, writing: writing, dry_run: dry_run)
        exit 1 if rows.any? { |row| row[:error] || row[:refused] }
      end

      private

      def domain_names(domains, file, json:)
        names  = Array(domains).map { |name| name.to_s.strip }
        names += read_file(file, json: json) unless file.to_s.strip.empty?
        names  = names.reject(&:empty?).uniq
        error_exit('Give at least one domain, or --file', json: json) if names.empty?
        names
      end

      def read_file(path, json:)
        File.readlines(path, chomp: true).map(&:strip).reject { |line| line.empty? || line.start_with?('#') }
      rescue SystemCallError => ex
        error_exit("Cannot read #{path}: #{ex.message}", json: json)
      end

      # A missing domain in a batch is reported in its row and the batch goes
      # on, so Shared#resolve_domain (which exits) is not used here.
      def find_domain(name)
        Onetime::CustomDomain.load_by_display_domain(name) ||
          Onetime::CustomDomain.find_by_extid(name) ||
          Onetime::CustomDomain.find_by_identifier(name)
      end

      def show(name)
        domain = find_domain(name)
        return { input: name, error: 'Domain not found' } unless domain

        features = Onetime::DomainValidation::Features
        {
          input: name,
          display_domain: domain.display_domain,
          extid: domain.extid,
          status: :shown,
          override: features.override_strategy_name(domain),
          stored: domain.validation_strategy.to_s.strip.empty? ? nil : domain.validation_strategy.to_s,
          effective: features.effective_strategy_name_for(domain),
          install_strategy: features.effective_strategy_name,
        }
      end

      def change(name, strategy, dry_run, allow_unconfirmed)
        domain = find_domain(name)
        return { input: name, error: 'Domain not found' } unless domain

        result = Onetime::Operations::Domains::SetValidationStrategy.new(
          domain: domain,
          strategy: strategy,
          actor: Customers::Shared::CLI_ACTOR,
          dry_run: dry_run,
          allow_unconfirmed: allow_unconfirmed,
        ).call

        OT.info "[cli-domains-strategy] domain=#{result.display_domain} status=#{result.status} " \
                "requested=#{result.requested.inspect} dry_run=#{result.dry_run}"

        {
          input: name,
          display_domain: result.display_domain,
          extid: result.extid,
          status: result.status,
          refused: result.refused?,
          previous: result.previous,
          requested: result.requested,
          effective_before: result.effective_before,
          effective_after: result.effective_after,
          install_strategy: result.install_strategy,
          dry_run: result.dry_run,
        }
      rescue StandardError => ex
        # A blown-up apply has already been audited by the op.
        { input: name, error: "Failed: #{ex.message}" }
      end

      def output_text(rows, writing:, dry_run:)
        dry_run_header if writing && dry_run
        rows.each { |row| puts text_line(row) }
        return unless writing

        if dry_run
          dry_run_footer('write') if rows.any? { |row| row[:status] == :planned }
        elsif rows.any? { |row| row[:status] == :changed }
          puts
          puts 'Run `bin/ots domains verify DOMAIN` to refresh status under the new strategy now.'
        end
      end

      def text_line(row)
        name = row[:display_domain] || row[:input]
        return "#{name}: #{row[:error]}" if row[:error]

        case row[:status]
        when :shown
          source  = row[:override] ? 'set on the domain' : "install strategy (#{row[:install_strategy]})"
          ignored = row[:stored] && row[:override].nil? ? "; stored value '#{row[:stored][0, 32]}' is ignored" : ''
          "#{name}: #{row[:effective]} (#{source}#{ignored})"
        when :planned
          "#{name}: would change #{row[:effective_before]} -> #{row[:effective_after]}"
        when :changed
          "#{name}: changed #{row[:effective_before]} -> #{row[:effective_after]}"
        when :unchanged
          "#{name}: already #{row[:effective_after]}, nothing to change"
        else
          "#{name}: REFUSED (#{row[:status]}): #{REFUSAL_HINTS.fetch(row[:status], 'see the audit log')}"
        end
      end
    end

    register 'domains strategy', DomainsStrategyCommand
  end
end
