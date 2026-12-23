# Queue Maintenance

RabbitMQ queue arguments are **immutable** after declaration. Changing a queue argument on an existing queue causes `PRECONDITION_FAILED` errors on startup. Two approaches handle this gracefully; a third exists for dev or when message loss is acceptable.

## 1. Policies over Arguments (preferred)

Use RabbitMQ **policies** for operational parameters (`x-message-ttl`, `x-max-length`, etc.) instead of queue arguments. Policies are mutable at runtime — no queue recreation, no message loss.

DLQ TTL is managed this way. `bin/ots queue init` applies the `dlq-ttl` policy automatically via the Management API. `bin/ots queue status` reports active policies.

To change the TTL without a deploy:

```bash
# Update TTL on all DLQs at runtime (no queue deletion, no code deploy)
rabbitmqctl set_policy dlq-ttl "^dlq\." '{"message-ttl": 259200000}' --apply-to queues
```

Or update `DLQ_MESSAGE_TTL` in `lib/onetime/jobs/queues/config.rb` and re-run `bin/ots queue init`.

To keep DLQ messages longer than `DLQ_MESSAGE_TTL` (7 days), raise `QueueConfig::LEASE_REFUSAL_TTL` with the policy. It is how long the record of a message refused at the lease takeover limit is kept, and it is computed from `DLQ_MESSAGE_TTL` (an hour more), not read from the broker:

- With `DLQ_MESSAGE_TTL` changed in code, it follows.
- With the policy raised by `rabbitmqctl`, or never applied (the DLQs then have no TTL), it stays at 7 days and 1 hour until the constant is changed and deployed.

`DlqEmailConsumerJob` keeps a refused non-auth email in `dlq.email.message` only while its record exists. Once the record expires, the next run discards the email. A record gets its TTL when it is written, so change the constant before the policy; records written earlier keep their old expiry.

Reserve queue arguments for structural properties that define the queue's identity (e.g. `x-dead-letter-exchange`). Move operational tunables (TTL, max-length, overflow behavior) to policies.

## 2. Versioned Queues (when a structural argument must change)

Two-phase migration, analogous to a DB column rename across releases:

**Release 1** — Add the new queue, bridge consumers:
- Declare `dlq.email.message.v2` with updated arguments
- Deploy consumers that read from both v1 and v2
- Route new dead letters to v2

**Release 2** — Remove the old queue:
- Confirm v1 is drained (no pending messages)
- Remove v1 consumer bindings
- Delete the old queue

## 3. Nuclear: `bin/ots queue reset --force`

Deletes and recreates all queues from `QueueConfig::QUEUES` definitions. **Destroys in-flight messages.** Acceptable for dev environments. Not suitable for primary work queues with unprocessed messages.

```bash
bin/ots queue reset --force
```

## 4. Retired queues

Removing a queue from `QueueConfig::QUEUES` stops the declarator from declaring it. The broker keeps the durable queue and whatever is in it; `bin/ots queue reset --force` deletes only the queues still in `QUEUES`. Delete a retired queue by hand once no running process publishes to it:

```bash
rabbitmqctl delete_queue email.message.schedule
```

| Queue | Retired | Why |
| --- | --- | --- |
| `email.message.schedule` | #4844 | No consumer ever read it. Messages expired (per-message TTL or the 24h queue TTL) into `dlq.email.message`, where `DlqEmailConsumerJob` discards non-auth templates, so the delayed expiration warnings published to it were never sent. `ExpirationWarningJob` now publishes to `email.message.send` at scan time. |
