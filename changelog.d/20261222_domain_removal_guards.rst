Added
-----

- ``bin/ots domains doctor`` reports ``removal_unfinished`` for a custom
  domain whose removal started and did not finish, for example because the
  process was stopped, and prints the ``bin/ots domains remove`` command
  that finishes it. The check reports only.

Fixed
-----

- Removing a custom domain no longer deletes a domain that was given to
  another organization while the removal was stalled. A removal that lost
  its lock on the domain name before it deleted anything stops and leaves
  the domain record in place. Once a removal has started, the domain cannot
  be transferred, or given to an organization when it has none
  (``domains create``, ``domains repair --org-id``): the change is refused
  with a message to finish the removal. Before, a repair, create or
  transfer could report success for a domain the removal then deleted.
- ``bin/ots domains resolve-collisions --apply`` skips a group whose plan
  keeps a record with an unfinished removal. Before, it deleted the other
  records of the name.
- Transferring a custom domain that keeps changing during the transfer
  answers with a try-again message. Before, the admin API returned a
  server error.
