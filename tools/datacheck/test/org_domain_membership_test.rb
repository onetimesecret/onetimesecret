# tools/datacheck/test/org_domain_membership_test.rb
#
# frozen_string_literal: true

require_relative 'test_helper'

module Datacheck
  class OrgDomainMembershipTest < TestCase
    COMMAND = 'org-domain-membership'

    def test_dirty_json_reports_every_category
      result = dirty(COMMAND, '--json')
      report = result.json

      assert_equal 1, result.status
      # organization:legacy:v1:domains matches SCAN but not the org id
      # pattern, so it is not counted.
      assert_equal(
        {
          'success' => false,
          'orgs_scanned' => 2,
          'zset_members_checked' => 12,
          'domains_scanned' => 14,
          'domains_with_org_id' => 11,
        },
        report['summary'],
      )
      assert_equal %w[phantoms orphans stale missing errors], report.keys - ['summary']
      assert_equal %w[dom_emptyorg dom_moved dom_nilorg], ids(report, 'phantoms')
      assert_includes report['phantoms']['examples'],
        {
          'objid' => 'dom_moved',
          'display_domain' => 'moved.example.com',
          'zset_org_id' => 'org_a',
          'actual_org_id' => 'org_b',
        }
      assert_equal [{ 'objid' => 'dom_ghost', 'zset_org_id' => 'org_a' }], report['orphans']['examples']
      assert_equal [{ 'objid' => 'dom_stale_org', 'display_domain' => 'staleorg.example.com', 'org_id' => 'org_gone' }],
        report['stale']['examples']
      # This check does not skip class-level names, so owners is reported.
      assert_equal %w[dom_unlisted owners], ids(report, 'missing')
    end

    def test_dirty_text_report
      result = dirty(COMMAND)

      assert_equal 1, result.status
      assert_includes result.stdout, "=== Organization Domain Membership Validation Report ===\n"
      assert_includes result.stdout, "  dom_nilorg (nilorg.example.com)  zset=org_a  actual=nil\n"
      assert_includes result.stdout, "  dom_emptyorg (emptyorg.example.com)  zset=org_b  actual=\n"
      assert_includes result.stdout, "ORPHAN: 1 [WARN]\n"
      assert_includes result.stdout, "RESULT: FAIL - 7 inconsistencies found.\n"
    end

    def test_clean_data_passes
      text = clean(COMMAND)
      json = clean(COMMAND, '--json').json

      assert_equal 0, text.status
      assert_includes text.stdout, "RESULT: OK - No inconsistencies detected.\n"
      assert json['summary']['success']
      assert_equal 1, json['summary']['orgs_scanned']
    end
  end
end
