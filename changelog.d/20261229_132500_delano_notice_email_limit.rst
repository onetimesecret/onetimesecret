Security
--------

- One address now receives at most 10 notices of each kind per hour about a
  password change, a new sign-in, two-factor authentication, a role change or a
  removal from an organization, and at most 30 per hour about revealed secrets.
  Before, these notices had no limit, so a person could fill the inbox of an
  address that is not theirs. The action itself is never refused. The new
  ``NOTICE_EMAIL_LIMIT_*`` variables change the limits or turn them off. (!5502)
