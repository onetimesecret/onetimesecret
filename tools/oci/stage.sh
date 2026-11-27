#!/usr/bin/env bash
#
# tools/oci/stage.sh — bin/oci stage: build the application image once per
# pipeline and push it to the project's container registry, where the jobs
# that test it pull it (docs/planning/2026-1110-gitlab-ci-migration-plan.md,
# §4.6 "Image build"). Nothing here publishes: Docker Hub and GHCR get their
# images from .github/workflows/build-and-publish-oci-images.yml.
#
#   - The build is the bake target `main` for linux/amd64 with the
#     development version arguments of the GitHub test jobs
#     (ALLOW_DEV_VERSION=true as in ci.yml's check-oci-image, VERSION=ci-test
#     as in e2e.yml). check-oci-image itself passes no VERSION, so the image
#     it boots keeps the placeholder version of package.json; container
#     validation here boots the one image, with ci-test. docker/bake.hcl
#     stays the owner of image names: the staging reference replaces the
#     target's tags on the command line (`--set main.tags=`), so the file
#     needs no mode for it and the publish workflow's use of the file is
#     unchanged.
#   - OCI_PLATFORM names another single platform. No pipeline sets it. It is
#     for a run on a machine of another architecture, such as a job started
#     with glci on an arm64 workstation, where linux/amd64 would be built
#     and run under emulation.
#   - The reference is $CI_REGISTRY_IMAGE/staging:pipeline-$CI_PIPELINE_ID.
#     The tag is unique to the pipeline, and its `pipeline-` prefix is what
#     the registry cleanup policy matches (tools/oci/README.md).
#   - After the push the registry is asked which digest the tag has, and
#     OCI_IMAGE_REF=<name>@<digest> is written to tmp/ci/oci-image.env, which
#     the job declares as a dotenv report. Consumers pull that reference
#     (bin/oci pull), never the tag.
#   - In a GitLab CI job the checkout loses group and other write access
#     first. GitLab's Docker executor fetches the sources with umask 0000,
#     and COPY keeps a file's mode, so without this the image would carry
#     world-writable files that the image GitHub builds from the same commit
#     does not: a write that fails in the published image could succeed in
#     the one under test.
#
# Needs the predefined variables CI_REGISTRY, CI_REGISTRY_IMAGE,
# CI_REGISTRY_USER, CI_REGISTRY_PASSWORD and CI_PIPELINE_ID, and a Docker
# daemon with buildx.
set -euo pipefail

# shellcheck source=tools/oci/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

[ "$#" -eq 0 ] || oci_usage_error "usage: bin/oci stage"
[ -n "${CI_REGISTRY_IMAGE:-}" ] ||
  oci_die "CI_REGISTRY_IMAGE is not set: this runs in a GitLab CI job of a project whose container registry is enabled"
case "${CI_PIPELINE_ID:-}" in
  '' | *[!0-9]*) oci_die "CI_PIPELINE_ID is not a pipeline id: ${CI_PIPELINE_ID:-<empty>}" ;;
esac
oci_require_docker
docker buildx version > /dev/null 2>&1 || oci_die "docker buildx is not installed"

platform="${OCI_PLATFORM:-linux/amd64}"
[[ "$platform" =~ ^linux/[a-z0-9]+(/v[0-9]+)?$ ]] ||
  oci_die "OCI_PLATFORM is not one linux platform: ${platform}"

name="${CI_REGISTRY_IMAGE}/staging"
tag="pipeline-${CI_PIPELINE_ID}"
# The job's dotenv report: one line, OCI_IMAGE_REF=<name>@<digest>.
dotenv="${OCI_OUT_DIR}/oci-image.env"
bake=(docker buildx bake -f docker/bake.hcl
  --set "main.tags=${name}:${tag}"
  --set main.args.VERSION=ci-test
  --set main.args.ALLOW_DEV_VERSION=true
  --set "*.platform=${platform}")

cd "$OCI_REPO_ROOT"
rm -f "$dotenv"

if [ "${GITLAB_CI:-}" = true ]; then
  chmod -R go-w .
  printf 'bin/oci stage: removed group and other write access from the checkout\n'
fi

oci_registry_login

oci_section_start oci_bake_config "Resolved bake configuration"
"${bake[@]}" --print main
oci_section_end oci_bake_config

started=$SECONDS
oci_section_start oci_bake "Build ${name}:${tag} and push it"
"${bake[@]}" --push main || oci_die "the build or the push of ${name}:${tag} failed"
oci_section_end oci_bake
printf 'bin/oci stage: built and pushed in %ss\n' "$((SECONDS - started))"

digest="$(docker buildx imagetools inspect "${name}:${tag}" --format '{{.Manifest.Digest}}')" ||
  oci_die "the registry does not serve ${name}:${tag} after the push"
[[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] ||
  oci_die "the registry gave no digest for ${name}:${tag} (got: ${digest:-<empty>})"

mkdir -p "$OCI_OUT_DIR"
printf 'OCI_IMAGE_REF=%s@%s\n' "$name" "$digest" > "$dotenv"
printf 'bin/oci stage: OCI_IMAGE_REF=%s@%s\n' "$name" "$digest"
