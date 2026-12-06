#!/usr/bin/env bash
#
# tools/ci/api-docs-diff.sh — bin/ci api-docs-diff: what a merge request
# changes in the OpenAPI documents (v1, v2, v3 and internal), as Bump.sh
# reports it. The `generate` and `diff` jobs of
# .github/workflows/bump-api-docs.yml, without their tokens (migration plan
# §4.11, §6.1).
#
#   1. Generate the documents from the checkout (`pnpm run openapi:generate
#      -- --force`) and check them as the workflow does: at least one
#      generated/openapi/openapi.*.json, each of them JSON.
#   2. Do the same for the merge request's base commit
#      (CI_MERGE_REQUEST_DIFF_BASE_SHA), in a second worktree with its own
#      node modules, because the generator and its dependencies are part of
#      what a merge request can change.
#   3. `bump diff <base document> <document>` for each one. With two files
#      the Bump.sh CLI needs no token: it sends both to Bump.sh, which
#      compares them. GitHub's job compares one file with the version
#      deployed on Bump.sh, using the tokens that deploy it.
#
# The verdict. Breaking changes are reported and do not fail the command, as
# on GitHub. A comparison that could not be made does fail it. GitHub's job
# reports every failure of `bump diff` as breaking changes and passes, so an
# authentication or network error looks like an API change there.
#
# How the two are told apart (read from bump-cli 2.9.12, dist/commands/diff.js
# and dist/api/error.js): with --fail-on-breaking, `bump diff` prints the
# diff on standard output and then exits 1 when it has a breaking change. An
# API or network error exits 100 or above, a usage error or a timeout exits
# 2, and an error the CLI did not expect exits 1 with nothing on standard
# output. So status 1 with a diff is a breaking change, and every other
# non-zero status is a failed comparison.
#
# A document that only one side generates is reported and not compared.
#
# Output, for the job's artifacts: generated/openapi/ (the merge request's
# documents, GitHub's `openapi-specs` artifact) and tmp/api-docs-diff/ (the
# base commit's documents under base/, and one <document>.txt per diff).
#
# The command writes under generated/ and tmp/, which git ignores, and
# removes the worktree it adds, so it runs outside a GitLab job too.
#
# BIN_CI_API_DOCS_ROOT replaces the checkout for the offline suite in
# tools/ci/tests/ only.
set -uo pipefail

# shellcheck source=tools/ci/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

[ "$#" -eq 0 ] || ci_usage_error "usage: bin/ci api-docs-diff"

# The comparison is the CLI's tokenless one. With a token and a documentation
# id in its environment, `bump diff` instead signs in and creates a version in
# that hub from the merge request's documents. No such variable exists in the
# project; this keeps one that is added later for the deploy out of here.
unset BUMP_TOKEN BUMP_ID BUMP_HUB_ID BUMP_BRANCH_NAME
base="${CI_MERGE_REQUEST_DIFF_BASE_SHA:-}"
[ -n "$base" ] ||
  ci_die "api-docs-diff compares a merge request with its base commit, and CI_MERGE_REQUEST_DIFF_BASE_SHA is empty"

cd "${BIN_CI_API_DOCS_ROOT:-$CI_REPO_ROOT}" || exit 1
shopt -s nullglob

docs=generated/openapi
out=tmp/api-docs-diff
base_tree=tmp/api-docs-base

# The npm script, not bin/openapi: a base commit from before tools/openapi/
# has only the script, and the script runs bin/openapi where it exists.
generate() { # <checkout>
  (cd "$1" && pnpm run openapi:generate -- --force)
}

# The workflow's "Validate generated JSON" step. Node reads the files: the
# job has it, and no jq.
check_documents() { # <checkout>
  local file found=0
  for file in "$1/${docs}"/openapi.*.json; do
    found=1
    node -e 'JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"))' "$file" ||
      ci_die "not JSON: ${file}"
    printf 'valid: %s\n' "$file"
  done
  [ "$found" -eq 1 ] || ci_die "no OpenAPI document was generated in $1/${docs}"
}

# shellcheck disable=SC2329 # called by the EXIT trap too
remove_base_tree() {
  git worktree remove --force "$base_tree" > /dev/null 2>&1 || true
  rm -rf "$base_tree"
  git worktree prune
}

ci_section_start api_docs_head "OpenAPI documents of the merge request"
rm -rf "$out"
rm -f "$docs"/openapi.*.json
generate . || ci_die "the OpenAPI generator failed on the merge request's checkout"
check_documents .
ci_section_end api_docs_head

ci_section_start api_docs_base "OpenAPI documents of the base commit ${base}"
remove_base_tree
trap remove_base_tree EXIT
git worktree add --detach "$base_tree" "$base" ||
  ci_die "cannot check out the base commit ${base}: the job needs the full history (GIT_DEPTH: 0)"
(cd "$base_tree" && pnpm install --frozen-lockfile) ||
  ci_die "pnpm install failed in the base commit's worktree"
generate "$base_tree" || ci_die "the OpenAPI generator failed on the base commit ${base}"
check_documents "$base_tree"
mkdir -p "${out}/base"
cp "${base_tree}/${docs}"/openapi.*.json "${out}/base/"
ci_section_end api_docs_base

names="$(for file in "$docs"/openapi.*.json "${out}/base"/openapi.*.json; do basename "$file"; done | sort -u)"
breaking=()
failed=()
for name in $names; do
  if [ ! -f "${out}/base/${name}" ]; then
    printf 'bin/ci api-docs-diff: %s is new in this merge request: nothing to compare\n' "$name"
    continue
  fi
  if [ ! -f "${docs}/${name}" ]; then
    printf 'bin/ci api-docs-diff: %s is generated at the base commit and not by this merge request\n' "$name"
    continue
  fi
  report="${out}/${name%.json}.txt"
  status=0
  ci_section_start "api_docs_${name%.json}" "bump diff ${name}"
  bump diff "${out}/base/${name}" "${docs}/${name}" --fail-on-breaking > "$report" || status=$?
  cat "$report"
  ci_section_end "api_docs_${name%.json}"
  if [ "$status" -eq 0 ]; then
    printf 'bin/ci api-docs-diff: %s: no breaking change\n' "$name"
  elif [ "$status" -eq 1 ] && [ -s "$report" ]; then
    printf 'bin/ci api-docs-diff: %s: BREAKING CHANGES (see the diff above)\n' "$name"
    breaking+=("$name")
  else
    printf 'bin/ci api-docs-diff: %s: bump diff failed with status %s; this is not a diff result\n' \
      "$name" "$status" >&2
    failed+=("$name")
  fi
done

if [ "${#breaking[@]}" -gt 0 ]; then
  printf 'bin/ci api-docs-diff: breaking changes in: %s\n' "${breaking[*]}"
fi
if [ "${#failed[@]}" -gt 0 ]; then
  ci_die "could not compare: ${failed[*]}. Breaking changes are reported above only for the documents that were compared."
fi
printf 'bin/ci api-docs-diff: compared the documents of %s with the checkout\n' "$base"
