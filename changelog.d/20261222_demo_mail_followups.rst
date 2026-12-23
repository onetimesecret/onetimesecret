Fixed
-----

- In demo mode the signed-in create form no longer preselects a lifetime
  saved in the browser that is longer than the purge interval. The
  organization's lifetime limit is published to the form capped at the
  interval, as the other lifetime limits already are. What an organization
  is entitled to is not changed.

- Test emails (the Colonel email tools, a sender domain's test email and
  ``bin/ots email test``) and ``bin/ots email send`` no longer report a
  message as sent when nothing was sent. When email delivery is turned off,
  or the recipient is on the suppression list, they fail and give the
  reason. The two commands exit with status 1.

- A test email sent from the Colonel email tools through the worker queue is
  reported as queued. The page said it was sent, although the worker could
  still skip it. The API response has ``sent: false`` with
  ``status: enqueued``.

- In demo mode, a sign-in with SSO that needs a confirmation link no longer
  says the link was sent when the account's address is not on a listed mail
  domain. It shows the same message as any other link that cannot be sent.

- In demo mode, ``bin/ots customers verify`` no longer says that a password
  reset link is emailed to an address the mail policy refuses, such as one
  outside ``MAIL_ALLOWED_DOMAINS``. It says that no mail is sent there and
  what to change. The demo mode guide lists the steps.
