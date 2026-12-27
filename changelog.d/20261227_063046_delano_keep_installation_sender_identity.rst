Security
--------

- Removing a custom mail sender, or the custom domain it belongs to, no
  longer deletes the mail provider identity that the installation's own
  mail is sent with. A provider has one identity per sender domain. Before,
  when a custom mail sender's address was on the domain of the
  installation's sender address (``emailer.from``), removing the sender
  deleted the identity for the installation as well. The same went for a
  sender on a parent of that domain where the installation's mail depends on
  the parent's identity (SES lets a verified domain cover its subdomains).
  Removing a sender on the installation's sender domain, or on any parent of
  it, now leaves the identity at the provider and reports ``kept``. Concerns
  installs with custom mail senders
  (``features.organizations.custom_mail_enabled``) on SES, SendGrid,
  Lettermint or SMTP2GO. (!5381)
