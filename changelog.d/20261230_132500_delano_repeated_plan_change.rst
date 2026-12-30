Fixed
-----

- A change to a plan, back, and to the same plan again within a few minutes is
  now applied to the Stripe subscription each time. Before, the last change
  could show in the organization while the subscription stayed on the earlier
  price. (!5558)
