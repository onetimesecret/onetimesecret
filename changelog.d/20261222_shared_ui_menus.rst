Fixed
-----

- The language menu works with the keyboard. Opening it moves focus to the
  selected language, Home and End go to the first and last item, Tab closes
  the menu, and closing it returns focus to the language button. Before,
  focus went to the top of the page when the menu closed. Picking the
  language that is already selected now closes the menu too.
- Screen readers can tell which language is selected, and the arrow keys
  reach the item that resets the language to the default. While a chosen
  language is still loading, the check mark is on that language. Before, it
  stayed on the previous one.
- A click anywhere outside the language menu closes it. Before, a click on
  most parts of the page left it open.
- An open language, organization or domain menu no longer measures the page
  on every frame. Its position is worked out again only when something
  moves or changes size.
- A custom domain whose brand description contains only spaces shows its
  domain name on the sign-in page and as the logo's text alternative.
  Before, both were blank.
- The version link in the footer opens in a new tab on every page, as it
  already did in the workspace. Screen readers no longer read out the mark
  between it and the "Powered by" link, whose tooltip no longer ends with
  the word "Version".
- A page without a logo or navigation in its header no longer starts with
  an empty band. On a custom domain with the sign-up and sign-in links
  turned off, the homepage now begins 32 pixels higher.
- After "Try again" on a receipt or burn page that failed to load, keyboard
  focus goes to what the page then shows. Before, it went to the top of the
  page.
