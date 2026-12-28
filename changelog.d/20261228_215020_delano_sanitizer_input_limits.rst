Security
--------

- The HTML input sanitizers now bound their input before parsing and fail
  closed on a parser error, as defense-in-depth alongside the nokogiri 1.19.8
  upgrade. (!5468)
