Fixed
-----

- ``bin/ots migrations rotate-pending-invitations --run`` no longer replaces an
  invitation link when it cannot mail the new one. With email delivery turned
  off, it stops and changes nothing. An invitation to an address on the
  suppression list keeps its link and is reported as failed. Before, without a
  job queue, the command replaced the links, sent nothing and reported success.
  (!5551)
