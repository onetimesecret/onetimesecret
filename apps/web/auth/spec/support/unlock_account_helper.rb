# apps/web/auth/spec/support/unlock_account_helper.rb
#
# frozen_string_literal: true

require 'cgi'
require 'securerandom'

# =============================================================================
# Unlock-account flow, driven the way a locked-out person drives it
# =============================================================================
#
# The account is locked, the unlock mail is requested through the real route,
# and the key is read out of the link in that mail. Taking the key from the
# mail rather than building it keeps the spec independent of how Rodauth
# shapes an emailed token (account id, separator, HMAC of the stored key).
#
# Loaded by spec_helper.rb and included explicitly by the groups that use
# it. It needs the helpers spec_helper.rb includes into `type: :integration`
# groups: `auth_db` (ProductionConfigHelper) and `csrf_json_post`
# (AuthRequestHelper).
#
# =============================================================================

module UnlockAccountHelper
  # Keep every auth email instead of delivering it. Call before the request
  # that sends the mail.
  def capture_auth_emails
    @captured_auth_emails = []
    allow(Onetime::Jobs::Publisher).to receive(:enqueue_email_raw) do |email, **|
      @captured_auth_emails << email
      true
    end
  end

  # Mark an account locked out, as Rodauth's invalid_login_attempted does
  # after max_invalid_logins failures (a row with a key and a deadline).
  def lock_account(account_id)
    auth_db[:account_lockouts].insert(
      id: account_id,
      key: SecureRandom.hex(16),
      deadline: Time.now + (24 * 60 * 60),
    )
  end

  def locked_out?(account_id)
    !auth_db[:account_lockouts].where(id: account_id).empty?
  end

  # Request the unlock mail for a locked account and return the key from the
  # link in it. Both expectations are preconditions of the caller: without a
  # real key the redemption under test would be refused and prove nothing.
  #
  # @param email [String] login of a locked account
  # @param host [String, nil] Host header to send, for a custom-domain surface
  # @return [String] the `key` parameter of the emailed link
  def emailed_unlock_key(email, host: nil)
    header 'Host', host if host
    csrf_json_post('/auth/unlock-account-request', login: email)
    expect(last_response.status).to eq(200),
      "Precondition failed: unlock-account-request returned #{last_response.status}: #{last_response.body}"

    key = Array(@captured_auth_emails).reverse_each.filter_map do |mail|
      mail[:body].to_s[%r{/unlock-account\?key=([^\s"'<>&]+)}, 1]
    end.first
    expect(key).not_to be_nil, 'Precondition failed: no unlock mail with a key was sent'

    CGI.unescape(key)
  end
end
