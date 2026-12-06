# tools/datacheck/test/orphan_domain_zset_leaks_test.rb
#
# frozen_string_literal: true

require_relative 'test_helper'

module Datacheck
  class OrphanDomainZsetLeaksTest < TestCase
    COMMAND = 'orphan-domain-zset-leaks'

    def test_dirty_json_reports_leaks
      result = dirty(COMMAND, '--json')
      report = result.json

      assert_equal 1, result.status
      # organization:legacy:v1:domains is counted before its org id is
      # parsed; owners is skipped before it is counted as orphaned.
      assert_equal(
        { 'success' => false, 'domains_scanned' => 14, 'orphaned_domains' => 3, 'org_zsets_checked' => 3 },
        report['summary'],
      )
      assert_equal %w[leaked errors], report.keys - ['summary']
      assert_equal %w[dom_emptyorg dom_nilorg], ids(report, 'leaked')
      assert_includes report['leaked']['examples'],
        {
          'objid' => 'dom_nilorg',
          'display_domain' => 'nilorg.example.com',
          'org_id' => 'org_a',
          'zset_key' => 'organization:org_a:domains',
        }
    end

    def test_dirty_text_report
      result = dirty(COMMAND)

      assert_equal 1, result.status
      assert_includes result.stdout, "=== Orphan Domain ZSET Leak Detection Report ===\n"
      assert_includes result.stdout, "  dom_emptyorg (emptyorg.example.com)  in organization:org_b:domains\n"
      assert_includes result.stdout, "RESULT: FAIL - 2 leaked orphans found.\n"
    end

    def test_clean_data_passes
      text = clean(COMMAND)
      json = clean(COMMAND, '--json').json

      assert_equal 0, text.status
      assert_includes text.stdout, "RESULT: OK - No leaked orphans detected.\n"
      assert_equal(
        { 'success' => true, 'domains_scanned' => 3, 'orphaned_domains' => 1, 'org_zsets_checked' => 1 },
        json['summary'],
      )
    end
  end
end
