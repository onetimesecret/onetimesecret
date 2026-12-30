# SSO-provisioned colonel cannot use their role (customer left unverified)

## Symptom

A user who first signed in through SSO holds `role: colonel` (or `admin` /
`staff`) but is treated as a plain customer. Login works, and
`bin/ots customers diagnose <email>` is clean: it reads the auth database, where
the account is already Verified. Confirm with the doctor, which compares Redis
against the auth database:

```bash
bin/ots customers doctor <email|extid>
# [HIGH] SSO-provisioned customer is unverified while its auth account is
#        Verified (system roles require mailbox_verified?)
```

`bin/ots customers show <email>` shows the Redis side: `role: colonel` next to
`verified: false`.

## Cause

Before v0.26.5 (#3973), the OmniAuth JIT signup path created the Rodauth
`accounts` row as Verified but wrote the Customer record with `verified: false`,
and nothing later reconciled the two — `after_verify_account` only fires in the
email-verification flow, which an SSO user never enters. System roles are
checked by `has_system_role?` (`lib/onetime/application/authorization_policies.rb`),
which tests `mailbox_verified?` before it reads the role, and an unverified
account never satisfies it, so the role was granted but never effective.

v0.26.5 verifies SSO customers at creation. Customers provisioned via SSO on an
earlier version stay unverified until repaired.

## Repair

Audit first, then apply. The `--all` sweep costs one auth-database read per
customer.

```bash
bin/ots customers doctor --all              # audit only: lists affected customers
bin/ots customers doctor --all --repair     # repairs every repairable finding
bin/ots customers doctor <email> --repair   # one customer
```

The `sso_customer_unverified` check (`Auth::Operations::Customers::Doctor`)
fires only when all three hold: the Customer is unverified, its
`provisioning_origin` is `sso_jit`, and its `accounts` row is Verified. The
repair mirrors that stored fact onto the Customer and writes Redis only; it
never touches the auth database. An existing `verified_by` is preserved; a
record with none is stamped `sso`. One `ColonelAuditEvent` per repaired customer.

An `sso` stamp is not mailbox proof, so a repaired record stamped `sso` still
cannot use a system role. Once you have confirmed the address, run
`bin/ots customers verify <email>`; see
[per-install-sso.md](../authentication/per-install-sso.md).

## What the doctor will not repair

- **Verification was withheld on purpose.** When the JIT hook deliberately left
  the customer unverified, it recorded why in `verification_hold`, and the
  doctor reports such a record at MEDIUM but never auto-repairs it, even with
  `--repair`. Holds are recorded only when the post-upgrade JIT flow creates a
  Customer; it does not add one to an existing Customer, so older unverified
  `sso_jit` records without a hold remain HIGH, repairable findings even if the
  IdP now asserts `email_verified: false`. The reason tells you what to check:

  | `verification_hold` | Meaning                                                   | Before verifying by hand                                        |
  | :------------------ | :-------------------------------------------------------- | :-------------------------------------------------------------- |
  | `idp_unverified`    | The IdP sent `email_verified: false` at sign-in            | Confirm the address with the IdP (or have the user verify there) |
  | `claim_unreadable`  | The IdP's `email_verified` claim could not be read         | Look for `omniauth_email_verified_claim_unreadable` in the auth log and fix the provider response first |

  Until the address is confirmed, a second provider that is trusted for email
  linking is not linked to this account by its address. The auth log has
  `omniauth_trusted_link_held` with a `recorded_hold`, and the person sees
  "An account with this email already exists". Verifying the account makes it
  linkable, and leaves every identity that is on it: check
  `external_identities` in `bin/ots customers diagnose <email>` before you do.

  Once the address is confirmed, verify via the colonel admin page or
  `bin/ots customers verify <email>`. The hold stays on the record. If an
  operator un-verifies the account later, SSO sign-ins are refused, whatever the
  provider says then, until an operator verifies it again.

  A verification by an operator also keeps the password, the API key and an
  email change that waits for its confirmation. If you do not know who set
  them, have the owner reset the password **before** you verify the account. The
  first password reset, emailed sign-in link or emailed SSO link on an account
  with a hold removes the identities, passkeys, second factors, API key and
  email change from before, and the owner gets an email with a list. After a
  verification by an operator, a reset leaves identities, passkeys and second
  factors in place.

- **A customer recreated at login without provenance.** When login finds an
  auth account but no Customer, it recreates one (`provisioning_origin:
  login_recovery`). If it cannot read the auth state it needs, it creates the
  record unverified and logs `customer_recreate_provenance_failed`. The auth
  account stays Verified, so the user is never asked to verify again. The
  doctor reports this as `recovered_customer_unverified` at MEDIUM and never
  repairs it. Confirm the address, then verify by hand as above.

## What the doctor will not catch

- **An SSO sign-in verified an existing account in v0.27.0 or earlier.** A
  person signed up with a password, never followed the emailed link and then
  signed in through SSO. That opened the account and left the customer record
  unverified. The check looks only at customers an SSO sign-in created, so it
  reports nothing. `bin/ots customers show <email>` prints `verified: false` for
  such a customer. Confirm the address with its owner, then verify by hand as
  above. For an account created on v0.27.0 it can find no customer at all: that
  release let the customer record expire seven days after the sign-up. The next
  sign-in creates the record again.
- **An SSO sign-in verified an existing account, and the customer record could
  not be written.** The sign-in goes on and is not repeated, so the customer
  stays unverified. The log has an error for `verify_sso_customer` with the
  `external_id`. Verify by hand as above, once the owner has confirmed the
  address.
- **The IdP withheld verification at sign-in.** When the identity provider
  asserted `email_verified: false` (or the claim could not be read), the JIT
  hook leaves the customer unverified on purpose and records the reason in
  `verification_hold`. The doctor reports such a record at MEDIUM but never
  auto-repairs it, even with `--repair`. Confirm the address with the IdP, then
  verify by hand via the colonel admin page or `bin/ots customers verify`.
- **Simple auth mode, or auth database unreachable.** The check is skipped
  silently and the customer reports healthy. If a full-mode sweep is quieter
  than expected, confirm the auth DB is up (`diagnose` reports
  `authdb_unavailable` when it is not) and rerun.
- **Role-index drift.** The doctor validates the `role` field, not the
  role index. If `bin/ots customers role list` disagrees with `show`, use the
  sibling fix from the same release (#3974):

  ```bash
  bin/ots customers role reconcile            # dry-run report
  bin/ots customers role reconcile --apply    # repair the index (no prompt)
  ```
