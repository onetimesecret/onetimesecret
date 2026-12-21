Added
-----

- Custom domain owners can label the Incoming Secrets memo, give senders
  an example and require a reference such as a ticket number. The memo
  stays optional by default. Senders see where their memo will appear,
  and the recipient email uses the label in effect at submission.

Changed
-------

- Custom domain submissions now return a validation error for memos over
  50 characters instead of silently shortening the reference.
