Security
--------

- The network lists of a custom domain's homepage are checked for size before
  they are parsed. A list with more than 1,000 entries, repeats included, or an
  entry longer than 100 characters is refused right away. The limit of 100
  distinct ranges per list has not changed. (!5461)
