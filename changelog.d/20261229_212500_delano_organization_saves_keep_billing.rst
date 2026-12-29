Fixed
-----

- A change to an organization's settings no longer undoes a plan change that
  arrives at the same time. Before, a new name, description or billing email
  wrote back the whole organization as it was when the request started. If
  Stripe reported a cancellation in that moment, the organization kept its paid
  plan. The same correction applies to an owner transfer, an email change, a
  change of billing currency, a billing email that comes from Stripe, and the
  related operator commands. This affects installations with billing enabled.
  (!5516)
