# Inspect a virtual host after domain verification loses its lock

An Approximated request can finish after the domain has been removed
and the verification process has lost its lock. The remote host may
still exist. A later registration can use the same name, so the failed
verification stops without sending a delete under the lost lease.

## Find the original request

Run these commands against the installation that made the request.

```sh
bin/ots audit list --verb domain.vhost_lease_lost --format json
bin/ots domains inspect-vhost EVENT_ID
```

Use the audit event's top-level `id` for `EVENT_ID`. Keep the event time,
domain public ID (`target`), hostname, provider ID (`vhost_id`) and HTTP
status (`create_status`) together in the operator record. The inspection
reads the local indexes and provider state and records an audit read.
If the last check that the provider recorded is more than five minutes
old, it asks the provider for a new check, which can take 30 seconds.
It never sends a delete or writes a domain.

For an internationalized name, the inspection asks the provider for the
ASCII form first and then for the Unicode form.

The audit event is best effort. If the cache is unavailable or the event
has expired, check the shipped ColonelAudit logs. For missing replies,
absent IDs or incomplete evidence, ask the provider to trace the original
request. A lookup by hostname alone cannot establish which host was
created by that request.

## Interpret the result

| Result | Action |
| --- | --- |
| `unknown_event`, `invalid_receipt`, `unconfirmed_creation` | Stop. Only a recorded 201 with a matching name and numeric ID can be inspected. A 200 can describe a pre-existing host. |
| `busy`, `registered` | Leave the host alone. Retry after ongoing work finishes. Investigate even a stale local index entry before proceeding. |
| `unconfigured`, `indeterminate` | Check configuration, datastore and provider availability. A by-name 404 cannot confirm that the original ID is gone. |
| `monitoring_stale` | The provider gave no check from the last five minutes, also when asked for a new one. This says nothing about traffic. Wait some minutes, because the provider limits these checks, and run the inspection again. |
| `identity_mismatch`, `active_or_uncertain`, `dns_uncertain` | Leave the host alone. Check reassignment, provider monitoring, DNS and traffic with the provider. |
| `manual_review` | Continue with the checks below. The report is a snapshot and confers no permission to delete. |

Only `manual_review` exits zero. It requires a matching provider ID,
hostname, target and port, no indexed registration at both checks,
recent negative traffic and TLS indicators, and DNS evidence of a move
off the cluster.

## Reconcile with the provider

1. Confirm with the operator responsible for the domain that the original
   registration was removed. Check both spelling variants and the domain
   index audit with `bin/ots domains doctor --all`. Verify the provider
   account, creation time, ID, incoming hostname, target, DNS, and traffic
   history. Stop on conflicting or incomplete evidence.
2. Before any approved removal, prevent registration, transfer, verification
   and provider configuration changes for the name across all writers.
   Drain in-flight requests. Repeat the inspection. If exclusive control
   cannot be maintained, leave the host intact and escalate to the provider.
3. Have the provider or authorized operator remove only the confirmed
   original ID. Keep the name reserved until the provider confirms that
   the same ID is gone. A successful request alone can mean removal is
   pending. Record the confirmation and time before resuming writers.

See the [Approximated API](https://approximated.app/docs/) and its
[removal guidance](https://approximated.app/guides/ruby-on-rails-custom-domains-guide/v8.1/).
