Changed
-------

- On the homepage with "Stay on page" turned on, Generate Password now
  opens the receipt, as it already did on the dashboard. The receipt is
  the only place the generated password is shown. Create Link still
  stays on the page.

Fixed
-----

- Cmd/Ctrl+Enter pressed in the passphrase box above the dashboard's
  secret form creates the secret again. Before, the box swallowed the
  shortcut.
- Cmd/Ctrl+Enter creates a secret only when it is pressed inside the
  creation form, or while no control has focus. Before, with text in the
  form, the shortcut created a secret from anywhere on the page, such as
  a link in the list of recent secrets.
- The passphrase, lifetime and recipient fields of the creation forms
  cannot be edited while the secret is being created, and the new entry
  in the recent secrets list is marked as passphrase-protected according
  to what was sent. Before, an edit made while the request was running
  could mark the entry wrongly.
- Leaving the page while a secret is being created no longer pulls you
  back to the receipt when the request finishes. A message says the
  secret was created.
- The menu beside the Create Link button closes with Escape after it was
  opened with the mouse in Safari or Firefox on macOS, and closes when
  focus moves elsewhere. Before, Escape did nothing there until a button
  of the menu had focus.
- A homepage on a custom domain that offers Create Link only shows one
  button. Before, it also showed the menu arrow, whose menu held nothing
  but Create Link.
- With text typed in the form, choosing Generate Password now shows a
  note saying why the button is off, with buttons to go back to the text
  or to clear it. Before, the text field was hidden and the button was
  greyed out with no explanation.
- Screen readers get the name of the menu arrow and the message after an
  action change from the locale files, so they can be translated, and
  the message no longer interrupts what is being read. The homepage form
  no longer adds English-only descriptions to the button group.
