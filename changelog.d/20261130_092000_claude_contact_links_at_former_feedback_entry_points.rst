Added
-----

- When ``CONTACT_URL`` is set, a Contact link now appears where the feedback
  control used to be: in the footer of public pages, account pages and
  custom domain pages, in the workspace footer links, under the receipt FAQ
  and in the notice shown when a language fails to load. With ``CONTACT_URL``
  unset, none of these links is shown. A footer that already lists Contact
  among its grouped links (``FOOTER_LINKS=true``) shows that one only.
- The workspace footer link row now follows ``WORKSPACE_LINKS`` alone.
  Before, turning ``FOOTER_LINKS`` off hid it as well.
- The "Have questions or need something custom?" block is back on the
  pricing page and the plan selector, now with a link. Set
  ``PRICING_CONTACT_URL`` (``site.interface.ui.pricing_contact_url``) to
  choose where it goes. When that is unset the link goes to ``CONTACT_URL``,
  and when both are unset the block is hidden.
