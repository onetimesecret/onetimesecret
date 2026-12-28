Security
--------

- A JSON request body can now nest at most 32 levels deep, the limit that form
  and query parameters already had. A deeper body gets a 400, as malformed JSON
  does. Before, a small body that nested very deep could keep a web thread busy
  for seconds, also without a session. Concerns every install. An API client is
  affected only if it sends JSON that nests deeper than 32 levels. (!5431)
