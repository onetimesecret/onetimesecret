Changed
-------

- The main site's Incoming Secrets confirmation page now says "Secret
  submitted" and points to the receipt, as custom domains already do. It
  said the message was delivered, but the page is shown once the secret is
  created, whether or not the notification email could be queued. The new
  wording is in English until the other languages are translated.

Fixed
-----

- ``POST /api/incoming/secret`` on a custom domain reads ``"memo": null``
  as no memo again. It was answered with a 422 even when the domain does
  not require a memo. A memo that is not text (a number, boolean, list or
  object) is still answered with a 422 on the ``memo`` field on custom
  domains; the main site accepts the same values as before.
- The memo field on the main site's Incoming Secrets form is announced by
  its visible label. Its accessible name was the placeholder text, so
  screen readers and voice control used a name that is not the one shown.
- An Incoming Secrets form on a custom domain no longer keeps requiring a
  memo for as long as the page stays open after one submission was refused
  for a missing memo. The form now reads the domain's settings again when
  that happens, which also brings the current label and example, and again
  when the sender clears the form.
- On custom domains the Incoming Secrets form asks for plain text when a
  memo contains HTML tags or character codes, for example ``<CASE-246>``. Such
  text was removed on submission with no notice, so an optional memo could
  reach the recipient empty. The API strips markup from the memo as before.
  The new message is in English until the other languages are translated.
