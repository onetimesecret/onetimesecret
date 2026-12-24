Changed
-------

- The OAuth consent page has a new design. It matches the sign-in page, follows
  the light or dark setting of your system, and shows which account you use and
  where you go next. The error page for a bad request has the same design. This
  affects only servers with ``AUTH_OAUTH_ENABLED=true``.
  (!5301)

Fixed
-----

- When an application asks for ``openid``, consent always includes it. Before, it
  was an empty box, and a person who missed it got a sign-in that the application
  refused. Offline access and the other permissions stay empty boxes.
  (!5301)

- The OAuth consent form works behind a proxy that sends ``Referrer-Policy:
  no-referrer``. Before, the browser posted the form with ``Origin: null``, and
  the server answered 403 Forbidden. The page now sets ``strict-origin`` itself,
  as the rest of the product does.
  (!5301)
