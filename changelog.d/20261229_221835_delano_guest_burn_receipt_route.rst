Fixed
-----

- A guest burn of a live secret no longer gives the receipt record while
  the guest ``receipt`` route is off, on API v2 and v3. The secret is
  burned as before, because the guest ``burn`` route is on. The answer
  has ``success`` and ``details`` and no ``record``. Before, the answer
  gave the receipt that the receipt view refuses to the same guest. This
  affects installations that set
  ``site.interface.api.guest_routes.receipt`` to false
  (``API_GUEST_RECEIPT=false``) and leave ``burn`` on. A caller with an
  account, and a guest while the ``receipt`` route is on, get the same
  answer as before. The API documentation for v2 and v3 shows the two
  answers, each with ``success``. The v2 burn schema accepts the numbers
  and booleans in a full receipt as well as their older string forms.
  The web app shows the secret as burned and stays on its page when the
  answer has no receipt. (!5519)
