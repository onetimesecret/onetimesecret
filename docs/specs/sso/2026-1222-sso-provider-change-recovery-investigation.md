# Investigate the best approach for existing users when a customer changes SSO identity provider

**The security rule is reasonable. The recovery is harder than what other products do**, and we give no warning before the issuer is changed. For these three users, though, the steps in the draft are the right ones to send, because we have nothing easier today.

**What others do when a customer changes identity provider**

| Product | Existing users |
|---|---|
| [Slack](https://slack.com/help/articles/360001845787-Change-your-single-sign-on-provider) | Slack emails each member a link to reconnect. It lasts 72 hours and admins can resend it. |
| [WorkOS](https://workos.com/docs/authkit/identity-linking) (SSO built into many SaaS apps) | Links automatically if the org has verified the email domain. Otherwise, the user verifies their email first. |
| [GitLab](https://docs.gitlab.com/user/group/saml_sso/) | Admins update each user's identity through an API, or users unlink and relink. |
| [GitHub](https://docs.github.com/en/enterprise-cloud@latest/organizations/granting-access-to-your-organization-with-saml-single-sign-on/viewing-and-managing-a-members-saml-access-to-your-organization) | An org owner can revoke a member's linked identity so they can link again. |

**How we compare**

- **Same:** we don't trust an email address just because the identity provider sends it. WorkOS calls that an account takeover risk too.
- **Harder:** our user has to create a password only to reconnect SSO. In Slack and WorkOS, access to the inbox can be enough.
- **Missing:** the org owner has no way to fix it for their members, and neither do we.

**You already worked on this in October.** The [migration decision](tenant-provider-migration.md) proposes an emailed confirmation link after a switch, close to Slack's approach. A later proposal in the repo puts prevention first: warn the owner and show how many members would be locked out before saving. I found neither in the v0.27.0 code.

**This customer matters to that plan.** Your build-order notes put the full migration on hold "until a second customer asks for a switch". This customer didn't ask, but it did switch, and three people were locked out. The warning would have covered this case, since changing the issuer is one of its triggers.
