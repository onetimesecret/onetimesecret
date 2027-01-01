Security
--------

- A workspace that shares a subscription bought in another region now follows
  a plan change made in the Stripe customer portal or the Stripe Dashboard.
  Such a change does not update the plan name in the subscription's metadata,
  and the other regions read the plan from there, so a workspace could keep
  the entitlements and limits of the earlier plan. The plan now comes from the
  product of the subscription's current price, or from the metadata as before
  if that product has no valid ``plan_id`` or belongs to another application.
  A subscription whose own metadata has no valid ``plan_id`` is handled as
  before. A workspace with an outdated plan is corrected when Stripe next sends
  an event for its subscription while that is active, on trial or past due.
  There is no fixed date for that. The billing log line ``Product names no
  plan, using subscription metadata`` shows a product that needs its metadata
  completed: until then the plan from the subscription's metadata stays in use.
  This applies to installs that share subscriptions across regions
  (``FEDERATION_SECRET``). (!5469)

- In a workspace that shares a subscription, an event that arrives late or is
  retried no longer replaces the result of a later update, pause or
  cancellation of the same subscription. A status such as ``unpaid`` is recorded
  before the plan is requested from Stripe. A subscription that waits for its
  customer to sign up is kept, for up to 90 days, if its plan is not available
  in the region at sign-up. The next event for the subscription then applies
  it. (!5469)
