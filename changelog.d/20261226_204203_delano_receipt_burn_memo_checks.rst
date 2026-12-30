Fixed
-----

- A burn request for a secret that was already revealed, burned or
  expired now answers ``success: false`` with the receipt, on API v2
  and v3. Before, it answered ``success: true`` with no receipt, as if
  the request burned it. The receipt of an expired secret is marked
  expired by the request, as the receipt view marks it. The
  ``details.title`` of a burn answer is "Secret not burned" when the
  request burned nothing. This includes a secret that another request
  reveals or burns while the burn runs. A guest gets this answer only
  while the guest receipt route is on; with that route off the answer
  is the 403 that the receipt view gives. (!5370)
- A receipt memo can be edited only while its creator is an active
  member with API access in the organization where the receipt is
  filed. Before, API access in any other organization of the creator
  was sufficient, also after removal from that organization. (!5370)
