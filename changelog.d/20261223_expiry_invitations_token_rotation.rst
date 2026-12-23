Fixed
-----

- An invitation that is revoked, accepted or declined at the moment it is
  resent stays that way. A resend, and
  ``bin/ots migrations rotate-pending-invitations``, wrote it back as
  pending with a working link. The check and the new link are now one atomic
  step; the resend answers that only pending invitations can be resent, the
  command counts the invitation as no longer pending, and nobody is mailed.
