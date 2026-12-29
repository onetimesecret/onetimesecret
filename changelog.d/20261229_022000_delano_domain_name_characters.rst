Security
--------

- A custom domain or share domain with characters that no domain name has
  (quotes, spaces, slashes, colons, ``@``) is refused. Before, such a name
  could become part of a secret link and of the email that carries the link.
  Letters of any script, digits, hyphens, underscores and dots work as before.
  (!5476)

- HTML emails escape every link address and the product name. (!5476)
