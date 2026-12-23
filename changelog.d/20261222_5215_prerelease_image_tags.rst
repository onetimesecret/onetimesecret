Fixed
-----

- A release tag with a suffix other than ``-rc``, such as
  ``v1.2.3-beta1``, moves the ``next`` image tag and no longer moves
  ``latest``. Before, only a tag with ``-rc`` in it was published as a
  pre-release image, while the release pages marked every tag with a
  suffix a pre-release. (!5215)
