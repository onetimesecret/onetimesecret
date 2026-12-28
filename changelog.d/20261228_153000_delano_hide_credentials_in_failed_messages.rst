Security
--------

- The admin pages for failed queue messages no longer show a value that is
  enough to act as somebody. The list of failed emails and the details of a
  templated email showed the reset, verification, invitation and secret links
  or the tokens they are made from. Before, only the details of a sign-in email
  that the auth system had written itself were hidden. The details and the
  list of failed session clean-ups showed the id of a live session. All of
  these are now replaced by a note. Recipient, sender, template and subject
  are still shown, and a replay still sends the original message.
  ``bin/ots queue dlq list`` shows the same shortened text;
  ``bin/ots queue dlq show`` still prints the whole message. (!5451)
