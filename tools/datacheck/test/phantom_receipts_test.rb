# tools/datacheck/test/phantom_receipts_test.rb
#
# frozen_string_literal: true

require_relative 'test_helper'

module Datacheck
  class PhantomReceiptsTest < TestCase
    COMMAND = 'phantom-receipts'

    def test_dirty_json_reports_every_category
      result = dirty(COMMAND, '--json')
      report = result.json

      assert_equal 1, result.status
      assert_equal(
        {
          'success' => false,
          'domains_scanned' => 2,
          'zset_members_checked' => 8,
          'receipts_scanned' => 9,
          'receipts_with_domain_id' => 7,
          'participations_checked' => 5,
        },
        report['summary'],
      )
      assert_equal %w[phantoms orphans stale missing drift_extra drift_gone errors], report.keys - ['summary']
      assert_equal %w[rcpt_nil rcpt_wrong], ids(report, 'phantoms')
      assert_includes report['phantoms']['examples'],
        { 'objid' => 'rcpt_nil', 'zset_domain_id' => 'dom_ok', 'actual_domain_id' => nil }
      assert_equal [{ 'objid' => 'rcpt_ghost', 'zset_domain_id' => 'dom_ok' }], report['orphans']['examples']
      assert_equal [{ 'objid' => 'rcpt_stale', 'domain_id' => 'dom_gone' }], report['stale']['examples']
      assert_equal [{ 'objid' => 'rcpt_unlisted', 'domain_id' => 'dom_ok' }], report['missing']['examples']
      assert_equal(
        [{ 'objid' => 'rcpt_extra', 'participations_claims' => 'custom_domain:dom_ok:receipts', 'domain_id' => 'dom_ok' }],
        report['drift_extra']['examples'],
      )
      # The set with an extra key segment is reported with no domain id.
      assert_equal %w[rcpt_noparts rcpt_ok], ids(report, 'drift_gone')
      assert_includes report['drift_gone']['examples'],
        { 'objid' => 'rcpt_ok', 'zset_key' => 'custom_domain:legacy:v1:receipts', 'domain_id' => nil }
    end

    def test_dirty_text_report
      result = dirty(COMMAND)

      assert_equal 1, result.status
      assert_includes result.stdout, "=== Phantom Receipt Detection Report ===\n"
      assert_includes result.stdout, "Participations checked:    5\n"
      assert_includes result.stdout, "  rcpt_nil  zset=dom_ok  actual=nil\n"
      assert_includes result.stdout, "  rcpt_extra  claims=custom_domain:dom_ok:receipts\n"
      assert_includes result.stdout, "  rcpt_ok  zset=custom_domain:legacy:v1:receipts  domain=\n"
      assert_includes result.stdout, "RESULT: FAIL - 8 inconsistencies found.\n"
    end

    def test_clean_data_passes
      text = clean(COMMAND)
      json = clean(COMMAND, '--json').json

      assert_equal 0, text.status
      assert_includes text.stdout, "RESULT: OK - No inconsistencies detected.\n"
      assert json['summary']['success']
      assert_equal 2, json['summary']['participations_checked']
    end
  end
end
