Security
--------

- The admin pages for failed emails and failed session clean-ups no longer
  show a value that is enough to act as somebody. The list and the details of
  failed emails showed the sign-in, reset, verification, invitation and secret
  links or the tokens they are made from. A rule that hides the body of a
  sign-in or reset email in the details existed, but it had no effect on the
  messages that the application queues. Failed session clean-ups showed the
  id of a live session. All of these are now replaced by a note. Recipient,
  sender, template and subject are still shown, and a replay still sends the
  original message. ``bin/ots queue dlq list`` shows the same shortened text;
  ``bin/ots queue dlq show`` still prints the whole message. (!5451)
