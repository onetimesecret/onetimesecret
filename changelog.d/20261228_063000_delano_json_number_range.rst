Fixed
-----

- A JSON request body with a number out of the range of a double precision
  float (about 1.8e308) now gets a client error. Before, such a number could
  give a 500, or keep a request busy for a long time. (!5436)
