Fixed
-----

- Visitors are no longer refused (403) or shown an empty error (500) on
  every page because another site on the same parent domain set a cookie
  with commas in its value. A repeated session cookie is still refused
  and cleared, also when the two arrive in separate ``Cookie`` header
  lines. (!5371)
- A multipart request with a part header that the parser cannot read,
  such as a text part labelled ``charset=utf-16``, now gets the same 400
  answer as other malformed multipart bodies instead of an empty 500.
  Its log line shows the path with secret identifiers redacted, and
  the class and the place of the parser error. (!5371)
