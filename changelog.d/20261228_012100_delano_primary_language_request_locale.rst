Security
--------

- A request in a language the app ships only in regional variants, such as
  French, now always gets one of those variants from the server. Before, the
  server could use a language code that has no translations, and a request
  that needed a translated message or mail ended with an error. In simple mode
  a sign-up did. So did a password reset request without background jobs, but
  only for an address that has an account. The app's own forms send a full
  language code and were not affected. Concerns installs with
  ``I18N_ENABLED=true`` and Catalan, Danish, French, Greek, Italian, Māori,
  Portuguese, Slovenian or Swedish among their locales. (!5420)
