Security
--------

- In full authentication mode, a completed password reset now also ends the lock
  that follows too many wrong passwords, and starts their count again. Before,
  the new password was refused until the lock ended, up to a day later, or was
  removed with the emailed unlock link. The length of the lock and the number of
  wrong passwords that start it are the same as before. (!5580)
