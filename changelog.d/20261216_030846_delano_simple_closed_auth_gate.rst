Fixed
-----

- In simple authentication mode, signing in or signing up while that action
  is turned off now redirects to the home page instead of failing with a
  server error. This also covers custom domains that have not opted in, and
  installs that run the custom domains feature on a host such as
  ``localhost``.
