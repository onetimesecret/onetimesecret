Fixed
-----

- Reopening Incoming settings during a save or deletion now waits for that
  change before loading the domain again. This keeps an earlier request
  from undoing the next edit in the same tab. (#2525)
