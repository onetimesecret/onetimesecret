# tools/datacheck/test/display_domain_index_test.rb
#
# frozen_string_literal: true

require_relative 'test_helper'

module Datacheck
  class DisplayDomainIndexTest < TestCase
    COMMAND = 'display-domain-index'

    def test_dirty_json_reports_every_category
      result = dirty(COMMAND, '--json')
      report = result.json

      assert_equal 1, result.status
      assert_equal(
        {
          'success' => false,
          'index_entries_checked' => 12,
          'domains_scanned' => 14,
          'domains_with_display_domain' => 13,
        },
        report['summary'],
      )
      assert_equal %w[stale mismatch missing errors], report.keys - ['summary']
      assert_equal [{ 'fqdn' => 'stale.example.com', 'objid' => 'dom_gone' }], report['stale']['examples']
      assert_equal %w[dom_blank dom_renamed], ids(report, 'mismatch')
      assert_includes report['mismatch']['examples'],
        { 'fqdn' => 'blank.example.com', 'objid' => 'dom_blank', 'actual_display_domain' => nil }
      assert_includes report['mismatch']['examples'],
        { 'fqdn' => 'old.example.com', 'objid' => 'dom_renamed', 'actual_display_domain' => 'new.example.com' }
      # The class-level key custom_domain:owners:object is skipped, not missing.
      assert_equal %w[dom_dupe dom_renamed dom_unindexed], ids(report, 'missing')
      assert_includes report['missing']['examples'],
        { 'objid' => 'dom_dupe', 'display_domain' => 'ok.example.com', 'indexed_to' => 'dom_ok' }
      assert_empty report['errors']
    end

    def test_dirty_text_report
      result = dirty(COMMAND)

      assert_equal 1, result.status
      assert_empty result.stderr
      assert_includes result.stdout, "=== Display Domain Index Validation Report ===\n"
      assert_includes result.stdout, "Domains with display_domain: 13\n"
      assert_includes result.stdout,
        "STALE: 1 [WARN]\n  Index entry points to a domain object that no longer exists\n  " \
        "stale.example.com  objid=dom_gone\n"
      assert_includes result.stdout, "  blank.example.com  objid=dom_blank  actual=\n"
      assert_includes result.stdout, "  dom_dupe (ok.example.com)  indexed_to=dom_ok\n"
      assert_includes result.stdout, "MISSING: 3 [WARN]\n"
      assert_includes result.stdout, "RESULT: FAIL - 6 inconsistencies found.\n"
    end

    def test_clean_data_passes
      text = clean(COMMAND)
      json = clean(COMMAND, '--json')

      assert_equal 0, text.status
      assert_includes text.stdout, "STALE: 0 [OK]\n\nMISMATCH: 0 [OK]\n\nMISSING: 0 [OK]\n\n"
      assert_includes text.stdout, "RESULT: OK - No inconsistencies detected.\n"
      assert_equal 0, json.status
      assert json.json['summary']['success']
      assert_equal 3, json.json['summary']['index_entries_checked']
    end

    def test_max_examples_limits_examples_not_counts
      text = dirty(COMMAND, '--max-examples=1')
      json = dirty(COMMAND, '--max-examples=1', '--json').json

      assert_includes text.stdout, "  ... and 2 more\n"
      assert_equal 3, json['missing']['count']
      assert_equal 1, json['missing']['examples'].size
    end
  end
end
