Fixed
-----

- An email, billing event, notification, session revocation sweep, DNS record
  check, sender domain validation or favicon fetch whose
  worker is killed mid-job (SIGKILL, out of memory) is now processed when
  RabbitMQ redelivers the message. Before, the redelivery found the
  worker's idempotency key and was acked as a duplicate, so the email (a
  password reset or verification link, for example) or the billing event
  was lost and never reached the dead letter queue. If a worker loses its
  connection while it is still working, the message can now be processed
  more than once; with the Mailkube backend, an email that renders the same
  on each run is still sent once. A message whose worker dies during four deliveries in a row is
  redelivered a fifth time and that copy is sent to the dead letter queue
  without being processed. Every message the dying worker was working on
  counts a delivery, so a healthy message can be sent there too; replay it
  rather than discard it.
