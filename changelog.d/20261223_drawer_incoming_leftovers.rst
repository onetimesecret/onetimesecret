Fixed
-----

- The override form in the admin console's domain list asks the operator to
  retype the domain name before it changes the verification status, as the
  domain detail page does. The form sent the confirmation header by itself,
  so one click was enough. It also closes when the operator opens another
  domain; before, the choices made for one domain were still set in the form
  of the next. It closes after a verification from the drawer too; before, an
  override applied next could set the domain back to unverified. When nothing
  was changed, it no longer reports a success.
- When the file of the incoming form's confirmation page is missing after a
  deployment, the form stays on screen and says that the secret was
  submitted. Before, the page reloaded before that message could be read and
  left an empty form, so the sender could send the secret again. The two
  creation forms now say that the secret was created when its receipt page
  does not open.
- When sending from the incoming form fails, the keyboard focus returns to
  the control the sender used. When the server refuses the reference, the
  focus moves to that field if the control is still disabled or was replaced.
  The two creation forms already gave the focus back.
