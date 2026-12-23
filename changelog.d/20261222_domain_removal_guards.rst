Added
-----

- ``bin/ots domains doctor`` reports ``removal_unfinished`` for a custom
  domain whose removal started and did not finish, for example because the
  process was stopped. ``bin/ots domains remove DOMAIN --apply`` finishes
  it. The check reports only.

Fixed
-----

- Removing a custom domain no longer deletes a domain that was given to
  another organization while the removal was stalled. A removal that lost
  its lock on the domain name before it deleted anything stops and leaves
  the domain record in place. Once a removal has started, adding,
  repairing or transferring the same domain is refused with a message to
  finish the removal. Before, a repair, create or transfer could report
  success for a domain the removal then deleted.
- Transferring a custom domain that keeps changing during the transfer
  answers with a try-again message. Before, the admin API returned a
  server error.
