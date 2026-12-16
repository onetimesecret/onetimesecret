Fixed
-----

- Sender DNS checks now explain timeouts and duplicate SPF or DMARC
  records on the affected row. Amazon SES shows DKIM and MAIL FROM
  results separately, including MX and SPF at the same hostname. (#4052)
