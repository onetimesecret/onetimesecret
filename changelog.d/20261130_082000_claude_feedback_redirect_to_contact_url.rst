Changed
-------

- ``GET /feedback`` now redirects to ``CONTACT_URL`` with a temporary (302)
  redirect when ``CONTACT_URL`` is set, so bookmarks and older links to the
  removed feedback page reach your contact or support page. This applies on
  the canonical domain only. On a custom domain, and when ``CONTACT_URL`` is
  unset, ``/feedback`` stays Not Found. A ``CONTACT_URL`` that is neither an
  ``http(s)`` URL nor a site-relative path (a ``mailto:`` link, for
  example) does not redirect.
