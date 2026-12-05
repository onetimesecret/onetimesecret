# tools/datacheck/lib/datacheck/check.rb
#
# frozen_string_literal: true

require 'json'
require 'redis'
require 'uri'

module Datacheck
  # What the four checks shared as copies when they were scripts: the
  # constructor, the connection, the success test, the text and JSON reports,
  # and the helpers for Familia's key and value shapes.
  #
  # A check subclasses it and declares, as constants:
  #
  #   HELP        its --help text
  #   TITLE       the heading of its text report
  #   COUNTERS    stats key => the label printed before the number, padded
  #               as printed; the keys are also the JSON summary keys
  #   CATEGORIES  the Category list it reports, in report order
  #   RESULT_NOUN what the RESULT line counts (default: inconsistencies)
  #
  # and implements #scan(redis) with its own detection logic. A check only
  # reads: tests/read_only_test.rb holds every check to that.
  class Check
    # One reported category. `key` is the stats key and the JSON key, `label`
    # heads it in the text report, `description` is used by both reports, and
    # `line` formats one example for the text report.
    Category = Data.define(:key, :label, :description, :line)

    RESULT_NOUN = 'inconsistencies'

    # Names in the objid position of custom_domain:*:object that are
    # class-level keys, not domains.
    CLASS_LEVEL_IDS = %w[display_domain_index owners instances].freeze

    attr_reader :stats

    def initialize(redis_url:, redis_db: nil, max_examples: 20, json_output: false)
      @redis_url    = redis_url
      @redis_db     = redis_db
      @max_examples = max_examples
      @json_output  = json_output

      @stats                                                        = self.class::COUNTERS.keys.to_h { |key| [key, 0] }
      self.class::CATEGORIES.each { |category| @stats[category.key] = [] }
      @stats[:errors]                                               = []
    end

    def run
      raise ArgumentError, 'Redis URL is required' unless @redis_url

      uri      = URI.parse(@redis_url)
      uri.path = "/#{@redis_db}" if @redis_db
      redis    = Redis.new(url: uri.to_s)

      scan(redis)

      if @json_output
        print_json_report
      else
        print_report
      end

      success?
    ensure
      redis&.close
    end

    def success?
      self.class::CATEGORIES.all? { |category| @stats[category.key].empty? }
    end

    private

    def scan(_redis)
      raise NotImplementedError, "#{self.class} must implement #scan"
    end

    # ── Helpers ─────────────────────────────────────────────────────────

    # The first capture of `pattern` in `key`, or nil.
    def key_id(key, pattern)
      match = key.match(pattern)
      match ? match[1] : nil
    end

    def extract_org_id(zset_key)
      key_id(zset_key, /^organization:([^:]+):domains$/)
    end

    # The objid of a custom_domain:{objid}:object key. With skip_class_keys,
    # nil for the class-level names in CLASS_LEVEL_IDS. Not every check
    # skips them; each passes what it always did.
    def extract_domain_objid(domain_key, skip_class_keys: false)
      objid = key_id(domain_key, /^custom_domain:([^:]+):object$/)
      return nil if skip_class_keys && CLASS_LEVEL_IDS.include?(objid)

      objid
    end

    # Familia v2 JSON-encodes values, so "abc" is stored as "\"abc\"". A
    # value that is not JSON is returned as stored; JSON null and non-string
    # JSON are nil.
    def unwrap_json_string(value)
      return nil if value.nil?
      return nil if value == 'null'

      parsed = JSON.parse(value)
      parsed.is_a?(String) ? parsed : nil
    rescue JSON::ParserError
      value
    end

    # ── Report ──────────────────────────────────────────────────────────

    def print_json_report
      report                                                      = { summary: { success: success? } }
      self.class::COUNTERS.each_key { |key| report[:summary][key] = @stats[key] }
      self.class::CATEGORIES.each do |category|
        entries              = @stats[category.key]
        report[category.key] = {
          count: entries.size,
          description: category.description,
          examples: entries.first(@max_examples),
        }
      end
      report[:errors]                                             = @stats[:errors].first(10)

      puts JSON.pretty_generate(report)
    end

    def print_report
      puts
      puts "=== #{self.class::TITLE} ==="
      self.class::COUNTERS.each { |key, label| puts "#{label}#{@stats[key]}" }
      puts

      self.class::CATEGORIES.each do |category|
        print_category(category.label, @stats[category.key], category.description, &category.line)
      end

      noun = self.class::RESULT_NOUN
      if success?
        puts "RESULT: OK - No #{noun} detected."
      else
        total = self.class::CATEGORIES.sum { |category| @stats[category.key].size }
        puts "RESULT: FAIL - #{total} #{noun} found."
      end
      puts

      return unless @stats[:errors].any?

      puts "Errors (#{@stats[:errors].size}):"
      @stats[:errors].first(10).each { |err| puts "  #{err}" }
      puts "  ... and #{@stats[:errors].size - 10} more" if @stats[:errors].size > 10
    end

    def print_category(label, entries, description)
      count  = entries.size
      status = count.zero? ? 'OK' : 'WARN'
      puts "#{label}: #{count} [#{status}]"

      if count > 0
        puts "  #{description}"
        entries.first(@max_examples).each do |entry|
          puts yield(entry)
        end
        puts "  ... and #{count - @max_examples} more" if count > @max_examples
      end

      puts
    end
  end
end
