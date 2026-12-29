Security
--------

- The ``participation_gc`` maintenance job no longer removes live invitations
  from an organization's list. Before, with ``auto_repair`` on, the owner could
  not see or revoke such an invitation, but its link continued to work. The job
  now also finds expired invitations and, with ``auto_repair`` on, deletes them.
  The ``phantom_cleanup`` job had the same defect for some members, domains and
  receipts that an earlier version stored. These jobs are off by default. (!5508)
