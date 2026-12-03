Security
--------

- **Check** ``FEDERATION_SECRET`` **before upgrading.** Where it or
  ``site.federation_secret`` is set, cross-region billing federation matches
  a workspace by the account email of its only active owner, and only once
  that owner has mailbox proof. The hash no longer comes from the billing
  email or the Stripe customer's email. The hash input carries a
  ``verified-mailbox-v1`` prefix, so no hash stored by an earlier release
  matches, and Stripe metadata uses ``account_email_hash`` in place of
  ``email_hash``. Follow "Roll out verified-mailbox federation" in
  ``docs/development/data-migrations.md``: record the UTC start time before
  the first region deploys and deploy every region; preview, then run with
  ``--run``, ``bin/ots migrations backfill-email-hash`` in every region and
  ``bin/ots migrations backfill-stripe-email-hash`` in every region that owns
  Stripe customers; then, in each receiving region, run
  ``backfill-stripe-email-hash --reconcile-deleted`` for each subscription
  Stripe deleted during the rollout. (!5017)

- ``backfill-email-hash --run`` moves a workspace that has a federated plan
  to the free plan in two cases: its stored hash differs from the new one,
  as every hash an earlier release wrote does, or it has no sole active
  owner with mailbox proof. Its preview counts these workspaces with the
  other updates. Direct subscriptions are unchanged. The procedure does not
  restore a workspace moved this way, and whether a later subscription event
  federates it again is not tested. Without the procedure, federated
  workspaces keep their current plan and stop receiving that subscription's
  changes, cancellations included. Pending subscriptions stored before the
  upgrade are never applied. (!5017)
