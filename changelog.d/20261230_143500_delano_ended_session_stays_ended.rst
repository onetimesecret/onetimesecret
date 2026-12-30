Security
--------

- A session that ended by a logout or a revoke now stays ended when another
  request of the same session is still in progress. Before, a copy of the old
  session cookie could be accepted for a short time after the logout, and a
  request that changes the session ID, such as a password change, could continue
  the ended session under a new ID. (!5561)
