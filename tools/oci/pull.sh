#!/usr/bin/env bash
#
# tools/oci/pull.sh — bin/oci pull: pull the image the build job pushed for
# this pipeline.
#
# OCI_IMAGE_REF comes from the build job's dotenv report (bin/oci stage) and
# has the form <name>@sha256:<digest>. An empty value, or one with a tag in
# place of the digest, stops the job here: a tag could point at another
# pipeline's image, and a job that tested that image would pass or fail on
# code that is not under test.
#
# In a GitLab CI job it logs in to the project's registry first, with the
# job's own credentials. Without them (a workstation) the pull is anonymous.
set -euo pipefail

# shellcheck source=tools/oci/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

[ "$#" -eq 0 ] || oci_usage_error "usage: bin/oci pull (the image is \$OCI_IMAGE_REF)"
ref="${OCI_IMAGE_REF:-}"
[ -n "$ref" ] ||
  oci_die "OCI_IMAGE_REF is empty: the build job's dotenv report did not reach this job (it needs that job with its artifacts)"
oci_is_digest_ref "$ref" || oci_die "OCI_IMAGE_REF is not <name>@sha256:<digest>: ${ref}"
oci_require_docker

if [ -n "${CI_REGISTRY_PASSWORD:-}" ]; then
  oci_registry_login
else
  printf 'bin/oci pull: no registry credentials in the environment; pulling without a login\n'
fi

started=$SECONDS
oci_section_start oci_pull "Pull ${ref}"
docker pull "$ref" ||
  oci_die "could not pull ${ref}. The registry's cleanup policy removes staging images after some days: run this pipeline's build job again, then this job"
oci_section_end oci_pull
printf 'bin/oci pull: %s in %ss\n' "$ref" "$((SECONDS - started))"
