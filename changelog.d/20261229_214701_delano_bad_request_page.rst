Fixed
-----

- A browser that opens a page with a query string that cannot be parsed,
  for example a link with a stray ``%`` at the end, now gets the ``400``
  answer as a short HTML page. Before, it got a line of JSON. The page
  tells the person to copy the full link and try again. It shows no part
  of the request, and it tells the browser to send no referrer. A request
  under ``/api/``, and each client that does not accept ``text/html``,
  gets the JSON answer as before.
