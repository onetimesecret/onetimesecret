Security
--------

- In full authentication mode with MFA on, a request for new recovery codes now
  ends all old ones, as the page says. Before, only the missing codes were
  added, so unused old codes still worked, and with four unused codes nothing
  changed. The upgrade itself ends no codes: people who asked for new codes
  because the old ones may be known to others should ask once more. (!5566)
- A request for new recovery codes is refused when MFA has been turned off in
  the meantime, in another session or by an operator. Before, it could leave
  codes on an account without an authenticator, and each later sign-in then
  asked for one of them. (!5566)
