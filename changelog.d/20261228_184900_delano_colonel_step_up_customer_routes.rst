Security
--------

- A colonel now has to confirm the password (step-up) for the same actions on
  the organization and domain APIs as in the Admin area: changing or removing a
  member, inviting one or resending the invitation, deleting an organization,
  removing a domain and deleting a domain config. The colonel role permits these in any organization, and those
  routes did not ask. Open the step-up window in the Admin area first. A colonel
  whose own role there permits the action is not asked, and customers see no
  change. A colonel's API token can no longer delete another organization's
  domain config. (!5460)
- Adding a member to an organization in the Admin area now asks for step-up, as
  changing a role does. A script that calls
  ``POST /api/colonel/organizations/:org_id/members`` needs a live window from
  ``POST /api/colonel/elevation`` first. With
  ``COLONEL_ELEVATION_ENABLED=false`` nothing asks for step-up. (!5460)
