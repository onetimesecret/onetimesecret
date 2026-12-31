#!/usr/bin/env bash
#
# tools/lint/version-pins.sh — bin/lint version-pins
#
# Guard using standard shell tools that asserts the Docker image tags
# stay in sync with the single-source-of-truth pin files (.node-version and
# .ruby-version). Any drift makes this exit non-zero so CI goes red.
#
# Checks:
#   - docker/base.dockerfile NODE_IMAGE_TAG major == .node-version major
#   - Dockerfiles, Gemfile.lock, and GitLab CI Ruby images match .ruby-version
#     exactly (Bundler refuses a different patch release)
#   - installer harness Ruby image tag matches .ruby-version exactly
#   - .oss-scanner/Dockerfile NODE_IMAGE_TAG major == .node-version major
#   - .devcontainer/Dockerfile RUBY_IMAGE_TAG version == .ruby-version
#   - .devcontainer/devcontainer.json node feature version == .node-version major
#     (devcontainer features can't read pin files, so those are duplicated by
#     necessity — this guard keeps the duplication in lockstep; C8 → C9)
#   - docker/compose/*.yml  ${OTS_IMAGE_TAG:-vX.Y.Z} app-image default ==
#     README quick-start pin (the source of truth the compose headers cite).
#     Every compose file is scanned; overlays that ship no app image (the
#     mailpit sidecar) are skipped, but the two stacks that must pin one
#     (full, simple) fail the guard if the pattern stops matching there.
#     Drift here ships a `docker compose up` that pulls an image predating the
#     compose file's own runtime contract — e.g. the /app/data volume-ownership
#     fix that only landed in v0.26.0 (issue #3892). A non-vX.Y.Z *default* (a
#     moving tag like `latest`) also fails the guard — the shipped quick-start
#     must name an immutable release (a runtime OTS_IMAGE_TAG override is the
#     caller's choice and out of scope).
#   - every Valkey image pin == the default line of docker/valkey-versions.conf
#
set -euo pipefail

# Run from the repo root regardless of how the script is invoked.
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$REPO_ROOT"

fail() { echo "FAIL: $1" >&2; exit 1; }

# --- Read pins --------------------------------------------------------
[[ -f .node-version ]] || fail ".node-version not found"
[[ -f .ruby-version ]] || fail ".ruby-version not found"

node_major="$(sed 's/[^0-9].*$//' .node-version | tr -d '[:space:]')"
[[ -n "$node_major" ]] || fail "could not read major version from .node-version"

ruby_full="$(tr -d '[:space:]' < .ruby-version)"
[[ -n "$ruby_full" ]] || fail "could not read .ruby-version"

lock_ruby="$(awk '/^RUBY VERSION$/{getline; print $2; exit}' Gemfile.lock)"
[[ "$lock_ruby" == "$ruby_full" ]] || fail "Gemfile.lock Ruby ($lock_ruby) does not match .ruby-version ($ruby_full)"
echo "PASS: Gemfile.lock Ruby ($lock_ruby) matches .ruby-version"

# --- Helper: extract an ARG <NAME>=<value> from a Dockerfile ----------
arg_value() {
  # $1 = file, $2 = ARG name; prints the value (text after '=', before any space)
  grep -E "^ARG[[:space:]]+$2=" "$1" | head -n1 | sed -E "s/^ARG[[:space:]]+$2=//" | cut -d' ' -f1
}

# --- Node image tag in docker/base.dockerfile -------------------------
base_df="docker/base.dockerfile"
[[ -f "$base_df" ]] || fail "$base_df not found"

node_tag="$(arg_value "$base_df" NODE_IMAGE_TAG)"
[[ -n "$node_tag" ]] || fail "NODE_IMAGE_TAG not found in $base_df"
if [[ "$node_tag" == "$node_major" || "$node_tag" == "$node_major"[.@-]* ]]; then
  echo "PASS: $base_df NODE_IMAGE_TAG ($node_tag) matches .node-version major ($node_major)"
else
  fail "$base_df NODE_IMAGE_TAG ($node_tag) does not start with .node-version major ($node_major)"
fi

# --- Ruby image pins (Bundler requires the exact patch) ---------------
scanner_df=".oss-scanner/Dockerfile"
for df in "$base_df" "Dockerfile" "$scanner_df" ".devcontainer/Dockerfile"; do
  [[ -f "$df" ]] || fail "$df not found"
  ruby_tag="$(arg_value "$df" RUBY_IMAGE_TAG)"
  [[ -n "$ruby_tag" ]] || fail "RUBY_IMAGE_TAG not found in $df"
  if [[ "$ruby_tag" == "$ruby_full" || "$ruby_tag" == "$ruby_full"[@-]* ]]; then
    echo "PASS: $df RUBY_IMAGE_TAG ($ruby_tag) matches .ruby-version ($ruby_full)"
  else
    fail "$df RUBY_IMAGE_TAG ($ruby_tag) does not start with .ruby-version ($ruby_full)"
  fi
done

# --- OSS Scanner Node image ------------------------------------------
scanner_node="$(arg_value "$scanner_df" NODE_IMAGE_TAG)"
[[ -n "$scanner_node" ]] || fail "NODE_IMAGE_TAG not found in $scanner_df"
if [[ "$scanner_node" == "$node_major" || "$scanner_node" == "$node_major"[.@-]* ]]; then
  echo "PASS: $scanner_df NODE_IMAGE_TAG ($scanner_node) matches .node-version major ($node_major)"
else
  fail "$scanner_df NODE_IMAGE_TAG ($scanner_node) does not start with .node-version major ($node_major)"
fi

# --- GitLab Ruby jobs use exact, digest-pinned images -----------------
for ci_file in ".gitlab/ci/lint.yml" ".gitlab/ci/ruby.yml"; do
  [[ -f "$ci_file" ]] || fail "$ci_file not found"
  ci_image="$(grep -E '^[[:space:]]*image:[[:space:]]*ruby:' "$ci_file" | head -n1 || true)"
  [[ -n "$ci_image" ]] || fail "Ruby image not found in $ci_file"
  if [[ "$ci_image" =~ ruby:([0-9]+\.[0-9]+\.[0-9]+)-[[:alnum:]-]+@sha256:[[:xdigit:]]{64}$ ]]; then
    [[ "${BASH_REMATCH[1]}" == "$ruby_full" ]] || fail "$ci_file Ruby image ($ci_image) does not match .ruby-version ($ruby_full)"
    echo "PASS: $ci_file Ruby image matches .ruby-version ($ruby_full) and pins a digest"
  else
    fail "$ci_file Ruby image ($ci_image) must pin an exact Ruby patch and digest"
  fi
done

# --- Installer harness image uses the exact Ruby patch ----------------
installer_script="tools/testsuite-installer/run.sh"
[[ -f "$installer_script" ]] || fail "$installer_script not found"
installer_image="$(grep -E '^IMAGE_BAREMETAL="ruby:' "$installer_script" | head -n1 | cut -d: -f2 | tr -d '"' || true)"
[[ "$installer_image" == "$ruby_full"-* ]] || fail "$installer_script Ruby image ($installer_image) does not match .ruby-version ($ruby_full)"
echo "PASS: $installer_script Ruby image matches .ruby-version ($ruby_full)"

# --- Devcontainer Node feature ---------------------------------------
dc_json=".devcontainer/devcontainer.json"
if [[ -f "$dc_json" ]]; then
  # e.g. "ghcr.io/devcontainers/features/node:1": { "version": "24" }
  dc_node="$(grep -A1 'features/node' "$dc_json" | grep -Eo '"version"[[:space:]]*:[[:space:]]*"[0-9]+"' | grep -Eo '[0-9]+' | head -n1)"
  [[ -n "$dc_node" ]] || fail "node feature version not found in $dc_json"
  if [[ "$dc_node" == "$node_major" ]]; then
    echo "PASS: $dc_json node feature version ($dc_node) matches .node-version major ($node_major)"
  else
    fail "$dc_json node feature version ($dc_node) does not match .node-version major ($node_major)"
  fi
else
  fail "$dc_json not found"
fi

# --- Compose app-image pin matches the README quick-start pin ---------
# The compose files pin onetimesecret/onetimesecret via ${OTS_IMAGE_TAG:-vX.Y.Z}.
# That default must match the tag the root README quick-start documents (the
# single source of truth the compose headers cite as "lockstep"), or a fresh
# `docker compose up` pulls an image that predates the compose file's own
# runtime contract (#3892). README is authoritative — it is also the tag the
# docker-run-readme smoke lane runs verbatim.
# `|| true` keeps a no-match grep from tripping `set -o pipefail` and killing
# the script before the explicit check below can name what went wrong.
readme_pin="$(grep -oE 'onetimesecret/onetimesecret:v[0-9]+\.[0-9]+\.[0-9]+' README.md | head -n1 | cut -d: -f2 || true)"
[[ -n "$readme_pin" ]] || fail "no pinned onetimesecret/onetimesecret:vX.Y.Z tag found in README.md"

# The stacks that must always pin an app image. Other compose files are still
# scanned, but a zero-match in one of these means the pattern moved (a silent
# skip is the failure mode this guard exists to prevent).
must_pin=(
  "docker/compose/docker-compose.full.yml"
  "docker/compose/docker-compose.simple.yml"
)
for required in "${must_pin[@]}"; do
  [[ -f "$required" ]] || fail "$required not found"
done

for cf in docker/compose/*.yml; do
  # Total app-image references vs. those with a parseable vX.Y.Z default. A
  # mismatch means a reference the pin pattern can't see (e.g. a `latest`
  # default, or a reshaped interpolation) — fail rather than skip it silently.
  refs="$(grep -cE 'onetimesecret/onetimesecret:\$\{OTS_IMAGE_TAG' "$cf" || true)"
  if [[ "$refs" -eq 0 ]]; then
    for required in "${must_pin[@]}"; do
      if [[ "$cf" == "$required" ]]; then
        fail "$cf pins no onetimesecret app image via \${OTS_IMAGE_TAG:-...} — pattern moved?"
      fi
    done
    continue  # overlay with no app image of its own (e.g. the mailpit sidecar)
  fi

  pinned=0
  while IFS= read -r tag; do
    pinned=$((pinned + 1))
    if [[ "$tag" == "$readme_pin" ]]; then
      echo "PASS: $cf OTS_IMAGE_TAG default ($tag) matches README pin ($readme_pin)"
    else
      fail "$cf OTS_IMAGE_TAG default ($tag) != README quick-start pin ($readme_pin) — bump both together (#3892)"
    fi
  done < <(grep -oE 'onetimesecret/onetimesecret:\$\{OTS_IMAGE_TAG:-v[0-9]+\.[0-9]+\.[0-9]+\}' "$cf" \
             | grep -oE 'v[0-9]+\.[0-9]+\.[0-9]+')

  [[ "$pinned" -eq "$refs" ]] || fail "$cf has $refs app-image reference(s) but only $pinned parseable vX.Y.Z default(s) — a non-vX.Y.Z default (e.g. 'latest') escapes the pin guard"
done

# --- Valkey images are the default line of docker/valkey-versions.conf ---
valkey_list="docker/valkey-versions.conf"
[[ -f "$valkey_list" ]] || fail "$valkey_list not found"
valkey_bad="$(awk '
  /^#/ || NF == 0 { next }
  NF != 4 || $2 !~ /^(default|nightly|upgrade)$/ || $3 !~ /^[0-9]+\.[0-9]+\.[0-9]+-trixie$/ || index($3, $1 ".") != 1 ||
    $4 !~ /^sha256:[0-9a-f]+$/ || length($4) != 71 || seen[$1]++ { print "line " NR; next }
  { roles[$2]++ }
  END { if (roles["default"] != 1 || roles["upgrade"] != 1) print "it needs one default and one upgrade" }
' "$valkey_list")"
[[ -z "$valkey_bad" ]] || fail "$valkey_list is not valid: $valkey_bad"
valkey_pin="$(awk '!/^#/ && $2 == "default" { print $3 "@" $4 }' "$valkey_list")"
valkey_files=(
  compose.test.yml
  docker/compose/docker-compose.full.yml
  docker/compose/docker-compose.simple.yml
  .devcontainer/compose.yaml
  tools/oci/lib.sh
  tools/host-seam/release-sweep.sh
  .github/workflows/ci.yml
  .github/workflows/debug-oci.yml
  .github/workflows/e2e.yml
  .github/workflows/visual.yml
  .github/workflows/visual-archive.yml
)
for vf in "${valkey_files[@]}"; do
  valkey_refs="$(grep -oE 'valkey(-io)?/valkey:[A-Za-z0-9._@:-]+' "$vf" | sed -E 's|^valkey(-io)?/valkey:||' | sort -u || true)"
  [[ "$valkey_refs" == "$valkey_pin" ]] ||
    fail "$vf names Valkey ${valkey_refs:-(none)}, and the default line of $valkey_list is $valkey_pin"
  echo "PASS: $vf Valkey image is the default line of $valkey_list"
done

echo "PASS: all version pins are in sync"
exit 0
