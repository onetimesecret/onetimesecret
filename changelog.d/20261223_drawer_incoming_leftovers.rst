Fixed
-----

- The override form in the admin console's domain list asks the operator to
  retype the domain name before it changes the verification status, as the
  domain detail page does. The form sent the confirmation header by itself,
  so one click was enough. It also closes when the operator opens another
  domain; before, the choices made for one domain were still set in the form
  of the next. When nothing was changed, it no longer reports a success.
