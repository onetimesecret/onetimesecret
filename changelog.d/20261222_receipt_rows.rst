Fixed
-----

- The Copy button on a row of the recent secrets lists shows an error
  message when the browser refuses the copy, and screen readers announce
  a successful copy. Before, a refused copy did nothing visible and a
  successful one was only shown as a change of the button's look.
- The padlock explanation on the homepage's recent secrets rows stays
  inside the card, wraps long text and closes with Escape, as it does on
  the Recent page. Before, it was fixed above the padlock on one line and
  could run past the card or sit under the page header.
- A memo edited on a recent secrets row shows the new text with a
  "Saving..." note while it is being saved. Before, the row went back to
  the old memo until the server answered. The memo text field also has a
  name for screen readers.
- When saving a memo fails, the row's memo field opens again with the
  text that was typed, ready to be sent again or dropped with Escape.
  Before, the row went back to the stored memo and the typed text was
  gone.
- Screen readers hear the new number of items when a recent secrets list
  grows or shrinks, on the homepage and on the Recent page. Before, the
  whole list was a live region, so any change inside a row could be read
  out, including background refreshes.
- Screen readers no longer present the Copy to clipboard button on a
  revealed secret as a toggle that stays pressed. On custom domain pages
  the button's spoken name is now the text shown on it, so voice control
  users can activate it by saying what they see.
