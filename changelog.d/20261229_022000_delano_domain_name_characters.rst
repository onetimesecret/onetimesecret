Security
--------

- A custom domain with characters that no domain name has (quotes, spaces,
  slashes, colons, ``@``) is refused, with the reason. A share domain with such
  characters is ignored, and the link is made on the domain the visitor is on.
  Before, such a name could become part of a secret link and of the email that
  carries the link. Letters of any script, digits, hyphens, underscores and
  dots work as before. (!5476)

- HTML emails escape every link address and the product name. (!5476)
