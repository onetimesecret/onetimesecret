Security
--------

- A workspace that shares a subscription bought in another region now follows
  a plan change made in the Stripe customer portal or the Stripe Dashboard.
  Such a change does not update the plan name in the subscription's metadata,
  and the other regions read the plan from there, so a workspace could keep
  the entitlements and limits of the earlier plan. The plan now comes from the
  product of the subscription's current price. Workspaces with an outdated
  plan are corrected by the next update of their subscription, at the latest
  its renewal. This applies to installs that set ``FEDERATION_SECRET``.
