Fixed
-----

- With the guest ``receipt`` route off and the guest ``burn`` route on, a visitor
  without an account can now burn a secret on the burn page of the web app.
  Before, the page read the receipt first and showed a load error. It now shows
  the burn form with no details of the secret. The form has a passphrase field,
  which stays empty for a secret that has no passphrase. After the burn the page
  shows the result and gives no link to the receipt page, which the site refuses
  to this visitor. (!5586)
