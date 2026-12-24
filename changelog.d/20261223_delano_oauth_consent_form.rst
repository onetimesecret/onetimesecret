Fixed
-----

- People can now approve an OAuth client on the consent page and return to that
  client. Before, the page failed with a server error, and the form behind it
  was refused with a 403. The code now returns by redirect unless the client
  asks for ``form_post``.
