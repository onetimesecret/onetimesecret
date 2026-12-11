# tools/datacheck/lib/datacheck/cli.rb
#
# frozen_string_literal: true

module Datacheck
  # The only parser in the package. bin/datacheck passes its arguments here
  # unchanged: the first names a check, the rest are that check's options.
  # Every check takes the same options, parsed as the scripts in scripts/
  # parsed them before they moved here.
  module CLI
    COMMANDS = {
      'display-domain-index' => Checks::DisplayDomainIndex,
      'org-domain-membership' => Checks::OrgDomainMembership,
      'orphan-domain-zset-leaks' => Checks::OrphanDomainZsetLeaks,
      'phantom-receipts' => Checks::PhantomReceipts,
    }.freeze

    # An unknown command. No command at all prints USAGE and exits 0, as
    # --help does. The checks keep 1 for "inconsistencies found" and for an
    # unknown option, as before; this is the code bin/testsuite uses for an
    # unknown command.
    EX_USAGE = 64

    USAGE = <<~USAGE
      Usage: bin/datacheck <command> [OPTIONS]

      Read-only integrity checks of the Redis data. Each command walks keys
      with SCAN, writes nothing, and exits 0 when it finds no inconsistencies
      and 1 when it finds some.

      Commands:
        display-domain-index      custom_domain:display_domain_index against the domain objects
        org-domain-membership     organization domain sets against each domain's org_id
        orphan-domain-zset-leaks  domains with no org_id that an organization still lists
        phantom-receipts          receipt domain sets, domain_id fields and participations

      Run `bin/datacheck <command> --help` for a command's options.
    USAGE

    extend self

    # Returns the process exit status.
    def run(argv)
      command, *args = argv

      case command
      when nil, '--help', '-h', 'help'
        puts USAGE
        return 0
      end

      check_class = COMMANDS[command]
      unless check_class
        warn "Unknown command: #{command}"
        warn USAGE
        return EX_USAGE
      end

      options = parse_args(args, check_class::HELP)

      check = check_class.new(
        redis_url: options[:redis_url],
        redis_db: options[:redis_db],
        max_examples: options[:max_examples],
        json_output: options[:json_output],
      )

      check.run ? 0 : 1
    end

    def parse_args(args, help)
      options = {
        redis_url: ENV['VALKEY_URL'] || ENV.fetch('REDIS_URL', nil),
        redis_db: nil,
        max_examples: 20,
        json_output: false,
      }

      args.each do |arg|
        case arg
        when /^--redis-url=(.+)$/
          options[:redis_url] = Regexp.last_match(1)
        when /^--redis-db=(\d+)$/
          options[:redis_db] = Regexp.last_match(1).to_i
        when /^--max-examples=(\d+)$/
          options[:max_examples] = Regexp.last_match(1).to_i
        when '--json'
          options[:json_output] = true
        when '--help', '-h'
          puts help
          exit 0
        else
          warn "Unknown option: #{arg}"
          exit 1
        end
      end

      options
    end
  end
end
