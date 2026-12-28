Security
--------

- A request body sent as ``application/json`` now gets a 400 when it nests
  deeper than 32 levels, the limit that form and query parameters already had.
  Malformed JSON gets the same answer. Before, a small body that nested very
  deep could keep a web process busy for seconds, also without a session.
  Concerns every install. An API client is affected only if it sends JSON that
  nests deeper than 32 levels. (!5431)
