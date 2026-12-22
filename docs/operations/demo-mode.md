# Run a disposable demo

Use a dedicated installation with its own datastore and mail queue. Use
synthetic data. Demo mode limits shared secrets and receipts. Accounts,
domains, activity events, logs, backups and queued messages have separate
lifecycles.

Set the same environment on the web, worker, scheduler and CLI processes,
then restart them together.

```dotenv
DEMO_MODE=true
DEMO_PURGE_INTERVAL=1200
```

The interval is optional. It defaults to 1,200 seconds (20 minutes) and must
be a positive whole number of seconds. A bad value stops startup in demo mode.
Billing is off even if `BILLING_ENABLED=true`. Public and custom-domain pages
request no indexing. A notice appears above the app, independently of any
dismissible announcement.

## What disappears

Run one scheduler (`bin/ots scheduler`). Every interval it burns live demo
shares and removes their receipts, including receipts for shares already
opened or burned. **A share created just before a sweep can disappear almost
immediately.** The period is also an upper bound on the initial database
lifetimes of both records, so they expire even if the scheduler stops.
Shorter lifetimes still apply.

A receipt the sweep cannot read or remove does not stop it. The sweep logs
the receipt's short ID, removes the rest, and the Jobs page records the run
as `partial`. `last_success_at` advances only after a sweep that left nothing
behind.

The create form and the Incoming Secrets form offer and show no lifetime
longer than the interval. The create form cannot offer less than 60 seconds:
with a shorter interval it shows 60 seconds, and the share is still removed
at the interval. An API request for a longer `ttl` is accepted and the share
is stored with the interval.

Only shares created in demo mode are marked for cleanup. Switching modes
leaves pre-existing ordinary shares and account verification links alone.
Turning demo mode off stops new sweeps after restart. It cannot undo a
purge or extend the expiration of a demo link. Start from a separate empty
installation for production.

## Mail

By default, demo mode disables outbound mail. To allow delivery, configure
the normal mail transport and set an explicit list of recipient domains.

```dotenv
MAIL_ALLOWED_DOMAINS=example.com,example.dev
```

Use bare mailbox addresses. Matching ignores domain case and requires an
exact match. List subdomains separately. A mixed list or ambiguous address
blocks the message. The delivery check also applies to custom mail providers
and queued messages. Existing validation and suppression rules can still
reject an address. A disabled or logging transport sends no mail.

Disabling mail does not change the provider that custom sender domains are
set up with: that stays `emailer.sender_provider`, or the configured
transport when it is unset.

A blocked message is not a delivery failure. It is logged as
`Blocked by demo mail policy`, the queue worker records it as skipped, and it
is neither retried nor moved to the dead-letter queue.

## Verify the running configuration

Each process logs a warning when it boots in demo mode:
`Demo mode is on: shared secrets and receipts are removed at every purge
interval, billing is off and mail is restricted`, with the interval and the
mail policy. A real installation that logs this line has `DEMO_MODE` set by
mistake: stop it and remove the variable.

Run `bin/ots demo status` in each service environment. Check the JSON for
`enabled`, `purge_interval`, `billing_enabled`, `mail_transport` and
`mail_allowed_domains`. Check that `scheduler_alive` is true and `schedule`
is `scheduled`. After the first interval, check that `last_success_at` (Unix
seconds) advances. The Colonel overview shows the web process's policy and
the last successful sweep. The Jobs page shows the latest run and errors.

For an end-to-end check, create a disposable guest link without a recipient.
After the next recorded sweep, check that both link and receipt are gone.
