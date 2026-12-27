Security
--------

- Removing a custom mail sender, or the custom domain it belongs to, no
  longer deletes the mail provider identity that the installation's own
  mail is sent with. A provider has one identity per sender domain. Before,
  when a custom mail sender's address was on the domain of the
  installation's sender address (``emailer.from``), or on a parent of that
  domain, removing the sender deleted the identity for the installation as
  well. Concerns installs with custom mail senders
  (``features.organizations.custom_mail_enabled``) on SES, SendGrid,
  Lettermint or SMTP2GO. (!5381)
