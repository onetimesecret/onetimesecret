Added
-----

- Each release now also moves an image tag for its version line: ``v1.2.3``
  moves ``v1.2``, for both images on Docker Hub and GHCR. The exact tags stay
  and never move. (!5569)

Fixed
-----

- A release for an older version line no longer moves the ``latest`` image tag
  back to that line, and an older pre-release no longer moves ``next`` back.
  (!5569)
