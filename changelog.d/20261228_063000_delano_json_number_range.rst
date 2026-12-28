Fixed
-----

- A JSON request body with a number out of the range of a double precision
  float (about 1.8e308) now gets a 400 on every route. Before, such a number
  could give a 500 or a slow answer.
