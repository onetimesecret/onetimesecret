Security
--------

- An email address must now be one single mailbox. Before, sign-up and other
  forms accepted some addresses that mail software reads as several addresses
  or as a different one, so the server could send mail to an address that it
  had not checked. This affects installations and custom domains that limit
  sign-up to certain email domains. Such an address is now refused, and no
  mail is sent to one that is already stored. (!5513)
