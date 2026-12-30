Security
--------

- Before HTML parsing, the plain-text sanitizer keeps the first 4,096
  characters and the email sanitizer rejects input over 512 characters.
  If the parser raises ``ArgumentError``, both sanitizers return empty text
  by default. Secret sharing rejects an oversized or unparseable recipient
  without selecting a later address. A failed memo parse leaves the saved
  memo unchanged. An explicit empty memo still clears it. (!5468)
