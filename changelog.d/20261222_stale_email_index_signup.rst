Fixed
-----

- Signing up with an address whose earlier, never-verified account had
  expired no longer fails with a server error. The expired record left an
  entry in the customer email index, and that entry is now released when
  the address signs up again.
