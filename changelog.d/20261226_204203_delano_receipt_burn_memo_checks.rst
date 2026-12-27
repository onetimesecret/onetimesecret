Fixed
-----

- A burn request for a secret that was already revealed, burned or
  expired now answers ``success: false`` with the receipt in its
  present state, on API v2 and v3. Before, it answered
  ``success: true`` with no receipt, as if the request burned it.
- A receipt memo can be edited only while its creator is an active
  member with API access in the organization where the receipt is
  filed. Before, API access in any other organization of the creator
  was sufficient, also after removal from that organization.
