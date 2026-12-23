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
