Security
--------

- One address now receives at most 10 notices of each kind per hour about a
  password change, a new sign-in, two-factor authentication, a role change or a
  removal from an organization. It receives at most 30 per hour about revealed
  secrets, and 30 about secrets that are about to expire. Before, these notices
  had no limit, so a person could fill the inbox of an address that is not
  theirs. The action itself is never refused, but the owner of many secrets gets
  no notice for those above the limit. The new ``NOTICE_EMAIL_LIMIT_*`` variables
  change the limits or turn them off. (!5502)
