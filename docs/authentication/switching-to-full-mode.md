# Switching from Simple to Full Auth Mode

**Last Updated:** 2025-10-23

## Overview

OneTimeSecret supports two authentication modes:

- **Simple Mode**: Lightweight authentication managed by Core app using Redis sessions
- **Full Mode**: Full-featured authentication using Rodauth with SQL database

Full mode enables:
- RDBMS requirement
- Multi-factor authentication (TOTP, WebAuthn)
- Passwordless login (magic links, security keys)
- Password reset functionality
- Enhanced security features (lockout, active sessions)
- Audit logging

## Prerequisites

Before switching modes:

1. **Database Setup**: Configure a SQL database (SQLite or PostgreSQL)
2. **Backup**: Back up your Redis data
3. **Downtime Window**: Plan for brief service interruption during migration
4. **Testing**: Test full mode in non-production environment first

## Migration Steps

### 1. Configure Database Connection

Set the top-level `mode` and `full.database_url` keys in `etc/auth.yaml`:

```yaml
# etc/auth.yaml
mode: full
full:
  database_url: "sqlite://data/auth.db"
```

Use `full.database_url_migrations` as well when using a separate migration
role with PostgreSQL. Session settings belong under `site.session` in
`etc/config.yaml`, not in `etc/auth.yaml`.

### 2. Database Migrations (Automatic)

**Migrations run automatically on first boot** when full auth mode is enabled.

The application will:
1. Detect missing schema on startup
2. Run all Rodauth migrations automatically
3. Create necessary tables, indexes, functions, and triggers
4. Log migration progress to application logs


**PostgreSQL-specific setup (one-time, before first boot):**

For PostgreSQL, create the database and roles first:

```bash
psql -U postgres -h localhost -f apps/web/auth/migrations/schemas/postgres/initialize_auth_db.sql
```

This creates:
- Database `onetime_authdb`
- Role `ots_migrator` (elevated privileges for migrations)
- Role `ots_user` (restricted privileges for runtime)

The initializer contains literal `CHANGE_ME_*` password placeholders; it does
not read passwords from environment variables. Replace them with strong,
unique values before running it, keep those values out of version control, and
URL-encode them when they contain URL-reserved characters.

Then configure environment variables with the same values:

```bash
export AUTHENTICATION_MODE=full
export AUTH_DATABASE_URL='postgresql://ots_user:<application-password>@localhost/onetime_authdb'
export AUTH_DATABASE_URL_MIGRATIONS='postgresql://ots_migrator:<migration-password>@localhost/onetime_authdb'
```

**SQLite:** No pre-setup needed. Database file created automatically.

**Manual migrations (optional):**

If you prefer to run migrations manually before boot:

```bash
bundle exec sequel -m apps/web/auth/migrations "$AUTH_DATABASE_URL_MIGRATIONS"
```

### 3. Sync Existing Customer Accounts

Migrate customer records from Redis to the SQL database.

The command requires the Familia v1→v2 data migration to be complete:
customers must be in Redis DB 0 with the `Customer.instances` index populated.
It does not migrate legacy customer data in DB 6/7/8. For a legacy installation,
run the data migration before continuing:

```bash
cd migrations/2026-01-28
bundle exec ruby jobs/pipeline.rb  # Transform data
bundle exec ruby jobs/06_load.rb   # Load customers into Redis DB 0
```

Then confirm the sync command reports one or more discovered customers before
running it with `--run`:

```bash
# Preview what will be migrated (dry-run mode)
AUTHENTICATION_MODE=full bin/ots customers sync-auth-accounts

# Execute the synchronization
AUTHENTICATION_MODE=full bin/ots customers sync-auth-accounts --run

# Verbose output for detailed progress
AUTHENTICATION_MODE=full bin/ots customers sync-auth-accounts --run -v
```

**What the sync command does:**
- Creates account records in SQL for all Redis customers
- Links accounts via `external_id` field (maps to customer `extid`). A row that
  already exists for the address of a customer is linked too, unless it may
  belong to somebody else (`Skipped (review)`); see
  [Before you link an existing row](#before-you-link-an-existing-row)
- Sets verification status based on customer state
- Gives an account that names its customer the customer's current address
  (`Address updated`). An address that was changed in simple mode is changed in
  Redis only, so an install that ran in full mode before has the old one in SQL.
  Emailed links that were sent to the old address stop working. A row is left
  as it is, printed and counted as `Address kept` when another open account has
  the address, or when the row was written in the last five minutes. The
  address in Redis always wins, so read the preview first. An account whose
  customer is not verified becomes unverified, and an operator verifies it with
  `bin/ots customers verify`. Each change is recorded in the audit trail as
  `customer.align_auth_email`
- Skips anonymous customers automatically
- Skips customers whose account closure was interrupted (`Skipped (closing)`):
  their auth account was deleted on purpose and is never re-created. Finish
  each with `bin/ots customers purge ID`
- Idempotent: safe to run multiple times

**Expected output:**
```
Auth Account Synchronization Tool
============================================================

Discovered 1,234 customers in Redis

DRY RUN MODE - No changes will be made
To execute synchronization, run with --run flag

Progress: 1234/1234 customers processed

============================================================
Synchronization Preview
============================================================

Statistics:
  Total customers:     1234
  Skipped (anonymous): 2
  Skipped (system):    0
  Skipped (existing):  0
  Skipped (closing):   0
  Skipped (review):    0
  Linked:              0
  Created:             1232
  Address updated:     0
  Address kept:        0
```

#### Before you link an existing row

A row in `accounts` can have the address of a customer record and not name it.
Everybody who can sign in to the row gets the customer record it is linked to,
so the sync does not link a row that may belong to somebody else. It leaves the
row alone when

- the row has an SSO identity (a row in `account_identities`), or
- its `external_id` names another customer, also one that is gone. An account
  that was closed while the install ran in simple mode leaves such a row, and
  the customer that has the address now can be somebody else.

Such rows are counted as `Skipped (review)`, and the preview and `--run` both
print a line for each: the account id, the customer's `external_id`, the masked
address, the SSO providers and the reason. The exit code stays 0. On the first
move to full mode there are none. All other rows of this kind, those with an
empty `external_id`, are linked: the preview prints
`Would link account <account_id> → extid <external_id>`. The next sign-in with a
password, a passkey or an emailed link does the same.

Until an operator links it, no sign-in to a row that names a customer that is
gone is accepted while another customer has the address. The person gets
"Your account needs attention from an administrator", and the auth log has
`login_blocked_account_of_removed_customer` with the `account_id` and the
`external_id` of the customer with the address. A password reset does not help:
it gives the row a new password and does not link it.

Look at each row that was left for review:

```bash
AUTHENTICATION_MODE=full bin/ots customers diagnose <external_id>
```

`has_password` and `external_identities` in the `auth_account` section, and
`webauthn_credentials` in the `mfa` section, show how people sign in to the row.
They do not show whose they are. An SSO identity that belongs to somebody else
has to be deleted from `account_identities` first.

A row that names a customer that is gone was set up before the customer record
with its address was made. Unless you know that both are the same person, delete
every way to sign in to the row before you link it. The owner of the customer
record then signs in with the password from simple mode or sets one with a
password reset:

```sql
DELETE FROM account_password_hashes WHERE id = <account_id>;
DELETE FROM account_webauthn_keys WHERE account_id = <account_id>;
DELETE FROM account_identities WHERE account_id = <account_id>;
DELETE FROM account_otp_keys WHERE id = <account_id>;
DELETE FROM account_recovery_codes WHERE id = <account_id>;
-- Emailed links that were not used yet, and sessions
DELETE FROM account_email_auth_keys WHERE id = <account_id>;
DELETE FROM account_password_reset_keys WHERE id = <account_id>;
DELETE FROM account_active_session_keys WHERE account_id = <account_id>;
-- Only where the install is an identity provider for other applications
DELETE FROM oauth_grants WHERE account_id = <account_id>;
```

When everything that is left belongs to the owner of the customer record, link
that one row:

```bash
# Shows the row and the customer, and writes nothing
AUTHENTICATION_MODE=full bin/ots customers sync-auth-accounts --link-account <account_id>

# Links it
AUTHENTICATION_MODE=full bin/ots customers sync-auth-accounts --link-account <account_id> --run

# Gives the account the internal login of the customer (preview without --confirm)
AUTHENTICATION_MODE=full bin/ots customers backfill-logins --confirm
```

The link is recorded in the audit trail as `customer.link_auth_account`. It is
refused for a closed account, for an address no customer has, for a customer
whose closure did not finish, and for a customer that another row names.

### 4. Verify Account Migration

Check that accounts were created correctly:

```bash
# For SQLite
sqlite3 data/auth.db "SELECT COUNT(*) FROM accounts;"
sqlite3 data/auth.db "SELECT id, email, external_id, status_id FROM accounts LIMIT 5;"

# For PostgreSQL
psql "$AUTH_DATABASE_URL" -c "SELECT COUNT(*) FROM accounts;"
psql "$AUTH_DATABASE_URL" -c "SELECT id, email, external_id, status_id FROM accounts LIMIT 5;"
```

Verify external_id linking:

```bash
# Check that accounts have external_id populated
sqlite3 data/auth.db "SELECT COUNT(*) FROM accounts WHERE external_id IS NULL;"
# Should return 0
```

### 5. Switch to Full Mode

Update your configuration:

```yaml
# etc/auth.yaml
mode: full
full:
  database_url: "sqlite://data/auth.db"
```

Or via environment:

```bash
export AUTHENTICATION_MODE=full
```

### 6. Restart Application

Restart the service through its normal process manager. For a local Puma
process, stop the existing process, then run:

```bash
RACK_ENV=development AUTHENTICATION_MODE=full PORT=3000 bundle exec puma -C etc/puma.rb
```

Then run the sync once more. It adds the customers who signed up, and updates
the addresses that were changed, between step 3 and the restart:

```bash
AUTHENTICATION_MODE=full bin/ots customers sync-auth-accounts --run
```

A customer with no row in `accounts` cannot sign in. Sign-up with the same
address creates nothing, and SSO with it is refused, unless it is install-wide
SSO through a provider
[trusted for email linking](per-install-sso.md#identity-linking-and-the-trusted-idp-flag).

### 7. Verify Authentication Works

Test the authentication flow:

1. **Login Test**: Log in with existing customer credentials
2. **Session Check**: Verify session persistence across requests
3. **Logout Test**: Confirm logout functionality
4. **Registration Test**: Create new account (if enabled)

Check Auth routes are mounted:

```bash
curl -I http://localhost:3000/auth/login
# Should return 200 or redirect, not 404
```

### 8. Enable Advanced Features (Optional)

After successful migration, configure advanced features:

**MFA (TOTP):**
```ruby
# apps/web/auth/config/features.rb
enable :otp, :recovery_codes
```

**WebAuthn (Security Keys):**
```ruby
enable :webauthn, :webauthn_login
```

**Magic Links:**
```ruby
enable :email_auth
```

Restart the application after enabling new features.

## Rollback Procedure

If issues occur, revert to simple mode:

1. Stop the application
2. Change `mode` to `simple` in `etc/auth.yaml`
3. Restart application
4. Customer data remains in Redis (unchanged)

**Note:** Accounts created during full mode will remain in SQL database but won't be used in simple mode.

## Troubleshooting

### Sync Command Shows "Advanced auth mode is not enabled"

**Cause:** `AUTHENTICATION_MODE` not set or set to `simple`
**Solution:** Run with `AUTHENTICATION_MODE=full` prefix

### Database Connection Errors

**Cause:** `AUTH_DATABASE_URL` not configured or database doesn't exist
**Solution:**
- Verify `full.database_url` in `etc/auth.yaml` or `AUTH_DATABASE_URL` in the environment
- Create database if it doesn't exist
- Check database permissions

### Customers Can't Log In After Switch

**Cause:** Accounts not synced or external_id mismatch
**Solution:**
```bash
# Re-run sync to fix links. A row counted as "Skipped (review)" is not linked:
# see "Before you link an existing row"
AUTHENTICATION_MODE=full bin/ots customers sync-auth-accounts --run

# Check specific account
sqlite3 data/auth.db "SELECT * FROM accounts WHERE email='user@example.com';"
```

### SSO Answers "Your account needs attention from an administrator"

**Cause:** The customer has no row in `accounts`. The auth log has an
`omniauth_blocked_customer_without_account` line with the customer's
`external_id`.
**Solution:** Run the sync as above. If the line comes back for the same
customer, run
`AUTHENTICATION_MODE=full bin/ots customers diagnose <external_id>`.

A line with an `account_id` is about a row that exists and does not name the
customer record. The sync does not link it when it has an SSO identity: look at
it and link it as described in
[Before you link an existing row](#before-you-link-an-existing-row).

On a custom domain the page says instead that the identity is not connected to
an account on this domain. The auth log has the same line. The sync creates the
row, but SSO on a custom domain never links an existing account by its address,
so the sign-in there is still refused. The ways forward are in the
[provider switch runbook](../runbooks/sso-provider-switch.md).

### Session Not Persisting

**Cause:** Session store mismatch between modes
**Solution:** Clear Redis sessions and have users log in again:
```bash
redis-cli KEYS "session:*" | xargs redis-cli DEL
```

## Post-Migration Tasks

1. **Monitor Logs**: Watch for authentication errors in first 24 hours
2. **Update Documentation**: Document any custom auth configuration
3. **Backup Database**: Add SQL database to backup routine
4. **Performance**: Monitor database query performance
5. **Security Audit**: Review enabled Rodauth features and configuration

## Maintenance

### Running Sync Again (Idempotent)

Safe to run sync command multiple times:

```bash
# Adds new customers and updates changed addresses since the last sync
AUTHENTICATION_MODE=full bin/ots customers sync-auth-accounts --run
```

### Checking Sync Status

Compare Redis and SQL counts:

```bash
# Redis customer count
redis-cli ZCARD customer:instances

# SQL account count
sqlite3 data/auth.db "SELECT COUNT(*) FROM accounts WHERE status_id IN (1, 2);"
```

### Handling New Features

When enabling new Rodauth features:

1. Check if additional migrations needed
2. Update feature configuration in `apps/web/auth/config/features.rb`
3. Test in development first
4. Restart application in production

## See Also

- [MFA Recovery Workflow](../../apps/web/auth/docs/mfa-recovery.md)
- Rodauth Documentation: http://rodauth.jeremyevans.net
- Auth Configuration: `apps/web/auth/config/`
