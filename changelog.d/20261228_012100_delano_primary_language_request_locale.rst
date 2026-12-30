Security
--------

- A request in a language the app ships only in regional variants, such as
  French, now gets one of those variants from the server. Before, the server
  could use a language code that has no translations. A request that needed a
  translated message or mail could then end with an error, or its mail was not
  sent. In simple mode a sign-up ended with an error. So did a password reset
  request without background jobs, but only for an address that has an
  account. The app's own forms send a full language code and were not
  affected. Concerns installs with ``I18N_ENABLED=true`` and Catalan, Danish,
  French, Greek, Italian, Māori, Portuguese, Slovenian or Swedish among their
  locales. (!5426)
