Security
--------

- Checkout no longer sells a plan at its complimentary $0 price. When a Stripe
  product had a $0 price and a paid price for the same interval, the plan
  catalog kept only one of them, and it could be the $0 one. Checkout and the
  plans page now use only the paid price, and plan changes and currency
  migrations refuse the $0 price. An operator can still put it on a
  subscription in the Stripe Dashboard. A price is complimentary when its
  amount is zero or its metadata has ``complimentary`` set to ``true``.
  (!5498)

Fixed
-----

- Subscriptions on the complimentary price and on the paid price of one
  interval now both resolve to their plan. Before, events for one of them
  failed because the catalog did not have its price. (!5498)

- A price that is added to a Stripe product now reaches the plan catalog if the
  plan has no price for that interval and the price is active and in the
  plan's currency. Before, it was skipped until the product itself changed or
  the catalog was cleared. (!5498)
