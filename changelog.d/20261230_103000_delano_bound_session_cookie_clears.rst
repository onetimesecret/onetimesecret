Security
--------

- The refusal of a request that carries the session cookie more than once now
  has a limit on its size. The refusal tells the browser to delete the repeated
  cookies, for each cookie name, domain and path in the request. Before, one
  request with many names and a long path could make a response large enough to
  use up the memory of a web worker, without an account. Each such request is
  still refused, and one refusal still clears the repeated cookies of an ordinary
  browser. Concerns installs where ``site.middleware.cookie_tossing`` is on,
  which is the default. (!5547)
