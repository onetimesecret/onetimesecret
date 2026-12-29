Security
--------

- The ``participation_gc`` maintenance job no longer removes live invitations
  from an organization's list. Before, with ``auto_repair`` on, the owner could
  not see or revoke such an invitation, but its link continued to work until it
  expired. The job now also finds expired invitations and, with ``auto_repair``
  on, deletes them. It and the ``phantom_cleanup`` job also no longer remove
  live members, domains and receipts that an earlier version stored in a
  different form. These jobs are off by default. (!5508)
