Security
--------

- A custom mail sender is verified only after its organization has published a
  TXT record on the sender domain (``_onetime-sender.<domain>``). The page with
  the DNS records shows the record. Before, the DNS records of the mail provider
  were enough. They are the same for each organization that names the domain, so
  an organization could send from a domain that a different one had set up. The
  record is not needed when the sender domain is the custom domain itself and a
  DNS check or an operator has confirmed its ownership. With the default
  ``passthrough`` validation strategy there is no such check, so new senders
  need the record there. A sender that is verified before the upgrade stays in
  use without the record, until a check finds a DNS record missing, the provider
  refuses the domain, the sender address changes, or the custom domain moves to
  a different organization. A test email from a sender domain without the proof
  is refused. Operators can list the sender
  domains that more than one organization uses with
  ``bin/ots domains shared-senders``. (!5539)
