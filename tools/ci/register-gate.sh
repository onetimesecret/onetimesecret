#!/usr/bin/env bash
#
# tools/ci/register-gate.sh — bin/ci register-gate derive|scan: the steps of
# the two register gates, .github/workflows/validate-register.yml and
# resolved-derive-gate.yml (migration plan §4.10).
#
#   derive <json|md,json> [--lint]
#       What the derive action of onetimesecret/translation-rules does
#       (.github/actions/derive/action.yml there): check that repository out
#       in .translation-rules/ and run its resolver for every governed
#       locale, writing .resolved/<locale>.json, and the translator guides
#       with `md`, under generated/i18n/. With --lint the resolver also lints
#       what it resolved and fails on an error finding.
#
#   scan
#       The content lint of validate-register.yml: each governed locale's
#       files under locales/content/<locale>/ against that locale's resolved
#       register, with the resolver's own lint_content.py from the checkout.
#       A forbidden register token fails the scan. Before each locale,
#       `bin/locale governance register-coverage` says whether its register
#       can enforce anything; that report never fails the scan.
#
# The checkout. TRANSLATION_RULES_REF is the release to derive at, a vX.Y.Z
# tag or a 40-hex commit, and TRANSLATION_RULES_COMMIT is the commit it must
# be. The command fetches the ref and stops unless HEAD is that commit,
# before it runs any file from the clone. A tag can be moved; the workflows
# pin the action that runs by commit for the same reason.
#
# The scan's scope, as in the workflow. Every governed locale, except in a
# merge request pipeline: there, only the locales whose content the merge
# request changes, unless it changes one of the gate's own files below, which
# scans every locale. A scan of every locale that finds none to scan fails: a
# wrong path or ref would otherwise pass.
#
# Where this differs from the workflows:
#   - Both linters print plain text; on GitHub they print workflow
#     annotations.
#   - A changed locale that has content and no resolved model fails a merge
#     request scan. The workflow counts the failure and then exits 0 when no
#     other locale was scanned.
#   - The requested ref must be the pinned commit. The workflows only check
#     that the ref resolved to some commit.
#
# Both subcommands write only under .translation-rules/ and generated/i18n/,
# which git ignores, so they run outside a GitLab job too.
#
# BIN_CI_REGISTER_ROOT replaces the checkout and BIN_CI_RULES_REPO the
# repository to clone, for the offline suite in tools/ci/tests/ only.
set -euo pipefail

# shellcheck source=tools/ci/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

usage="usage: bin/ci register-gate derive <json|md,json> [--lint] | bin/ci register-gate scan"

root="${BIN_CI_REGISTER_ROOT:-$CI_REPO_ROOT}"
rules_repo="${BIN_CI_RULES_REPO:-https://github.com/onetimesecret/translation-rules.git}"
rules_dir="${root}/.translation-rules"
emit_dir="${root}/generated/i18n"

# The files that define the gate on GitLab: the jobs with their pins, and
# this command. A merge request that changes one is scanned in full, so a
# new pin or a change to the scan is checked against every locale in the
# merge request that makes it.
GATE_FILES=(.gitlab/ci/frontend.yml tools/ci/register-gate.sh)

derive() { # <emit> [--lint]
  local emit="${1:-}" lint="${2:-}" ref commit spec sha generated_at
  local -a args
  [ "$#" -ge 1 ] && [ "$#" -le 2 ] || ci_usage_error "$usage"
  case "$emit" in
    json | md,json) ;;
    *) ci_usage_error "$usage" ;;
  esac
  case "$lint" in
    '' | --lint) ;;
    *) ci_usage_error "$usage" ;;
  esac

  # Both values are shape-checked before use, as the workflows check the ref.
  # `=~` matches the whole string, so a value with a second line is refused.
  # A refused value is printed escaped.
  ref="${TRANSLATION_RULES_REF:-}"
  commit="${TRANSLATION_RULES_COMMIT:-}"
  if [[ ! "$ref" =~ ^([0-9a-fA-F]{40}|v[0-9]+\.[0-9]+\.[0-9]+)$ ]]; then
    printf 'bin/ci register-gate: TRANSLATION_RULES_REF must be a 40-hex commit or a vX.Y.Z tag, not %q\n' "$ref" >&2
    exit 1
  fi
  if [[ ! "$commit" =~ ^[0-9a-f]{40}$ ]]; then
    printf 'bin/ci register-gate: TRANSLATION_RULES_COMMIT must be a 40-hex commit, not %q\n' "$commit" >&2
    exit 1
  fi

  ci_section_start register_checkout "translation-rules at ${ref}"
  spec="$ref"
  [[ "$ref" != v* ]] || spec="refs/tags/${ref}"
  git init -q "$rules_dir"
  git -C "$rules_dir" config remote.origin.url "$rules_repo"
  git -C "$rules_dir" fetch -q --depth 1 origin "$spec" ||
    ci_die "cannot fetch ${ref} from the translation-rules repository"
  git -C "$rules_dir" checkout -q --detach FETCH_HEAD
  sha="$(git -C "$rules_dir" rev-parse HEAD)"
  ci_section_end register_checkout
  if [ "$sha" != "$commit" ]; then
    ci_die "translation-rules ${ref} is commit ${sha}, and the pinned commit is ${commit}. The tag moved, or one of TRANSLATION_RULES_REF and TRANSLATION_RULES_COMMIT changed without the other. Nothing from the clone was run."
  fi

  # The commit's own date, in UTC, so a derive of one commit always writes
  # the same bytes (the action stamps it the same way).
  generated_at="$(TZ=UTC git -C "$rules_dir" show -s \
    --date=format-local:'%Y-%m-%dT%H:%M:%S+00:00' --format=%cd HEAD)"

  mkdir -p "$emit_dir"
  args=(--all "--emit=${emit}" --emit-dir "$emit_dir"
    --source-commit "$sha" --generated-at "$generated_at")
  [ -z "$lint" ] || args+=(--lint)
  ci_section_start register_derive "resolve every governed locale (${emit}${lint:+, with lint})"
  # The resolver finds rules/ and its schemas relative to its own checkout.
  (cd "$rules_dir" && python3 lib/resolver/resolve.py "${args[@]}") ||
    ci_die "the resolver failed at translation-rules ${ref} (${sha})"
  ci_section_end register_derive
  printf 'bin/ci register-gate: derived at translation-rules %s -> %s (generated_at %s)\n' \
    "$ref" "$sha" "$generated_at"
}

scan() {
  local resolved="${emit_dir}/.resolved" full=1 base gate_changed changed=""
  local fail=0 scanned=0 dir locale content_dir model mode
  local -A want=()
  [ "$#" -eq 0 ] || ci_usage_error "$usage"
  [ -d "${rules_dir}/rules/locales" ] ||
    ci_die "no translation-rules checkout in .translation-rules/: run bin/ci register-gate derive json first"
  cd "$root"
  shopt -s nullglob

  if [ "${CI_PIPELINE_SOURCE:-}" = merge_request_event ]; then
    base="${CI_MERGE_REQUEST_DIFF_BASE_SHA:-}"
    [ -n "$base" ] ||
      ci_die "a merge request scan needs CI_MERGE_REQUEST_DIFF_BASE_SHA to find the changed locales"
    gate_changed="$(git diff --name-only "${base}...HEAD" -- "${GATE_FILES[@]}")" ||
      ci_die "cannot read the merge request's diff against ${base}: the job needs the full history (GIT_DEPTH: 0)"
    if [ -n "$gate_changed" ]; then
      printf 'bin/ci register-gate: the merge request changes the gate (%s): scanning every governed locale\n' \
        "$(printf '%s' "$gate_changed" | tr '\n' ' ')"
    else
      full=0
      changed="$(git diff --name-only "${base}...HEAD" -- locales/content/ |
        sed -nE 's#^locales/content/([^/]+)/.*#\1#p' | sort -u)"
      for locale in $changed; do want["$locale"]=1; done
      printf 'bin/ci register-gate: merge request scope, changed content locales: %s\n' \
        "$(printf '%s' "${changed:-<none>}" | tr '\n' ' ')"
    fi
  fi

  for dir in "$rules_dir"/rules/locales/*/; do
    locale="$(basename "$dir")"
    [ -f "${dir}register.yaml" ] || continue
    if [ "$full" -eq 0 ] && [ -z "${want[$locale]:-}" ]; then
      continue
    fi
    content_dir="locales/content/${locale}"
    if [ ! -d "$content_dir" ]; then
      printf 'bin/ci register-gate: no app content for governed locale %s; skipping\n' "$locale"
      continue
    fi
    model="${resolved}/${locale}.json"
    if [ ! -f "$model" ]; then
      printf 'bin/ci register-gate: no resolved model for governed locale %s at %s: is the derive complete?\n' \
        "$locale" "$model" >&2
      fail=1
      continue
    fi
    scanned=$((scanned + 1))
    ci_section_start "register_${locale}" "lint ${locale}"
    # A register with no forbidden tokens makes the lint below skip every
    # string and pass. This names that gap. It is advisory: an empty list is
    # the right answer for some locales.
    # bin/locale of this checkout, which holds the tooling; the model path is
    # absolute, so the report reads the same file wherever the scan runs.
    "${CI_REPO_ROOT}/bin/locale" governance register-coverage --resolved "$model" || true
    # Exits 1 on a forbidden token, 2 on a configuration error and 3 when no
    # file matches. The shell expands the glob; with no file the linter gets
    # no path and exits 2. Each of them fails the scan.
    if ! python3 "${rules_dir}/lib/resolver/lint_content.py" \
      --resolved "$model" --content-root . "${content_dir}"/*.json; then
      printf 'bin/ci register-gate: forbidden register token (or scan error) in %s content\n' "$locale" >&2
      fail=1
    fi
    ci_section_end "register_${locale}"
  done

  if [ "$scanned" -eq 0 ]; then
    [ "$full" -eq 0 ] ||
      ci_die "no governed locale matched app content: the gate scanned nothing (a wrong path or ref?)"
    [ "$fail" -ne 0 ] ||
      printf 'bin/ci register-gate: no changed governed locale to lint; nothing to enforce on this merge request\n'
    exit "$fail"
  fi
  mode="changed-only"
  [ "$full" -eq 0 ] || mode="full"
  printf 'bin/ci register-gate: scanned %s governed locale(s) (mode: %s)\n' "$scanned" "$mode"
  exit "$fail"
}

case "${1:-}" in
  derive)
    shift
    derive "$@"
    ;;
  scan)
    shift
    scan "$@"
    ;;
  *) ci_usage_error "$usage" ;;
esac
