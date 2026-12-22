Fixed
-----

- A burn request that fails after you leave the burn or receipt page now
  shows an error message on the page you are on. Before, the failure was
  dropped and the secret could stay active without any notice.
- The receipt page waits at most five seconds for a burn request of the
  same secret that has not answered yet, then loads. Before, it stayed on
  the loading state for as long as that request was open.
- The recent secrets list keeps the rows it shows when a refresh returns
  a response the app cannot read. Before, the list was replaced by the
  empty state until the next good refresh.
- The Recent page leaves its error message once a later refresh loads the
  list. Before, one failed load kept the error on screen until the page
  was reopened.
- The receipt page and the burn page offer a Try again button when their
  data fails to load. Before, the message asked you to try again and the
  only way was to reload the page.
