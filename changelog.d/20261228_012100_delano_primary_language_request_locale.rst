Security
--------

- A request in a language the app ships only in regional variants, such as
  ``fr`` for ``fr_FR`` and ``fr_CA``, now gets one of those variants. Before,
  the page showed the default language, and a request that had to send a mail
  failed with an error and sent none. In simple mode, the answer to a password
  reset request or a sign-up could therefore show whether an address has an
  account. Concerns installs with ``I18N_ENABLED=true`` and Catalan, Danish,
  French, Greek, Italian, Māori, Portuguese, Slovenian or Swedish among their
  locales. (!5420)
