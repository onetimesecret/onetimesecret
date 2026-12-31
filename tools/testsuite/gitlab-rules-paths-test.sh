#!/usr/bin/env bash
#
# tools/testsuite/gitlab-rules-paths-test.sh
#
# Asserts that the GitLab path lists in .gitlab/ci/rules.yml select what the
# GitHub path filters select, and that the Ruby jobs in .gitlab/ci/ruby.yml
# use them.
#
# WHAT THIS PROTECTS
#
# The `ruby` and `typescript` lists in rules.yml are copies of the filters of
# the same names in ci.yml's `changes` job (`ruby` split in two: its Node
# entries are the `ruby-node` list, which only the simple lane and the
# frontend build add), and `auth` is a copy of
# .github/auth-paths.yml, all rewritten for GitLab: a pattern that ends in
# `/**` ends in `/**/*`, because GitLab's File.fnmatch matches a trailing
# `/**` one directory level deep (migration plan §7, S3 results). A path
# added on one side only, or a copied `/**` left as it is, makes a GitLab
# lane job skip a change that the GitHub job would run on. Nothing else fails
# when that happens: a job that rules:changes leaves out is simply absent
# from the pipeline, and the pipeline is green without it.
#
# The same holds for a lane that no job names. A directory added under
# tests/lanes/ runs nowhere until a job in ruby.yml lists it, so every lane
# must be in a job there or in the list below of lanes that run elsewhere.
#
# Which job runs a lane decides when it runs, and its overlay decides what it
# tests: a billing row without its overlay runs with billing off and passes,
# and an auth lane moved into the every-change job costs its minutes on every
# merge request. The table of jobs, lanes, overlays and services below is
# that policy. A row in ruby.yml that differs from it fails here.
#
# The weekly pipeline is a scheduled pipeline, where rules:changes is always
# true. A rule set that did not exclude it would add its jobs to that
# pipeline, and a job with no rules at all runs in every pipeline. So each
# rule set outside the weekly set starts with the not-weekly entry, each
# job's rules start with a rule set, and each job has rules.
set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TEST_DIR}/../.." && pwd)"
# shellcheck source=tools/testsuite/lib/assert.sh
source "${TEST_DIR}/lib/assert.sh"

ROOT_CONFIG="${REPO_ROOT}/.gitlab-ci.yml"
WORKFLOW="${REPO_ROOT}/.github/workflows/ci.yml"
AUTH_PATHS="${REPO_ROOT}/.github/auth-paths.yml"
RULES="${REPO_ROOT}/.gitlab/ci/rules.yml"
RUBY_JOBS="${REPO_ROOT}/.gitlab/ci/ruby.yml"
FRONTEND_JOBS="${REPO_ROOT}/.gitlab/ci/frontend.yml"
LANES_DIR="${REPO_ROOT}/tests/lanes"

printf '%s\n' "$ASSERT_SUITE"

for file in "$WORKFLOW" "$AUTH_PATHS" "$RULES" "$RUBY_JOBS" "$FRONTEND_JOBS"; do
  if [ ! -f "$file" ]; then
    printf 'FAIL: %s not found\n' "$file" >&2
    exit 1
  fi
done

# The patterns of one dorny/paths-filter filter in ci.yml, one per line,
# unquoted. Filters are 12-space keys inside the `filters: |` block, their
# patterns 14-space list items.
github_filter() { # <name>
  awk -v key="$1" '
    $0 == "            " key ":" { on = 1; next }
    on && /^            [a-z_]+:$/ { exit }
    on && /^              - / {
      sub(/^              - /, "")
      gsub(/^'\''|'\''$/, "")
      print
    }
  ' "$WORKFLOW"
}

# The patterns of .github/auth-paths.yml's `auth` list, one per line, unquoted.
github_auth_paths() {
  awk '
    $0 == "auth:" { on = 1; next }
    on && /^[^ #]/ { exit }
    on && /^  - / {
      sub(/^  - /, "")
      gsub(/^'\''|'\''$/, "")
      print
    }
  ' "$AUTH_PATHS"
}

# The items of one list under a top-level key of rules.yml (`.changes` for
# the path lists, `.rules` for the rule sets), unquoted. The list ends at the
# next key at its own depth or above.
gitlab_block() { # <top-level key> <name>
  awk -v top="$1" -v key="$2" '
    /^[^ #]/ { inside = ($0 == top ":") }
    inside && $0 == "  " key ":" { on = 1; next }
    on && /^ {0,2}[^ #]/ { exit }
    on && /^    - / {
      sub(/^    - /, "")
      gsub(/^'\''|'\''$/, "")
      print
    }
  ' "$RULES"
}
gitlab_list() { gitlab_block .changes "$1"; }

# One job of a GitLab CI file: from its key to the next top-level key.
gitlab_job() { # <file> <job>
  awk -v job="$2" '
    /^[^ #]/ { on = ($0 == job ":") }
    on
  ' "$1"
}

# The entries of a job's own `script:` in ruby.yml.
job_script() { # <job>
  gitlab_job "$RUBY_JOBS" "$1" | awk '
    $0 == "  script:" { on = 1; next }
    on && /^    - / { print; next }
    on { exit }
  '
}

# The lanes ruby.yml runs, one line each: "<job> <lane> <overlay> <services>",
# with "-" for no overlay and for no service beyond valkey and rabbitmq. A
# lane is a `LANE:` under a job's `variables:` or a row of its
# `parallel:matrix:`, where LANE_OVERLAY and LANE_EXTRA_SERVICES belong to
# the row they follow.
lane_rows() {
  awk '
    function flush(   n, i, names) {
      if (lanes == "") return
      gsub(/[][ ]/, "", lanes)
      n = split(lanes, names, ",")
      for (i = 1; i <= n; i++)
        print job, names[i], (overlay == "" ? "-" : overlay), (services == "" ? "-" : services)
      lanes = ""; overlay = ""; services = ""
    }
    /^[^ #]/ { flush(); job = $0; sub(/:$/, "", job); next }
    /^    LANE: / || /^      - LANE: / { flush(); lanes = $0; sub(/^.*LANE: /, "", lanes); next }
    /^        LANE_OVERLAY: / { overlay = $2; next }
    /^        LANE_EXTRA_SERVICES: / { services = $2; next }
    END { flush() }
  ' "$RUBY_JOBS"
}

# The names under a top-level key of rules.yml: the path lists of `.changes`,
# the rule sets of `.rules`.
block_names() { # <top-level key>
  awk -v top="$1" '
    /^[^ #]/ { inside = ($0 == top ":") }
    inside && /^  [a-z0-9-]+:$/ { sub(/^  /, ""); sub(/:$/, ""); print }
  ' "$RULES"
}
rule_set_names() { block_names .rules; }

# The `if:` expression of a rule set's first entry, without its quotes.
rule_if() { # <rule set>
  awk -v key="  $1:" '
    $0 == key { on = 1; next }
    on && /^    - if: / {
      sub(/^    - if: '\''/, "")
      sub(/'\''$/, "")
      print
      exit
    }
  ' "$RULES"
}

# Whether a GitLab rules `if:` expression is true for a set of variables:
# prints "yes" or "no". The variables are NAME=value arguments, and a name
# that is not given is unset (null), as in a pipeline that does not define
# it. It reads what the tier entries of rules.yml use: ==, !=, =~, !~, &&
# before ||, parentheses, "strings", null and /regular expressions/.
# Anything else is an error with no output, so an entry rewritten with
# other syntax fails its assertions here.
rule_matches() { # <expression> [NAME=value...]
  python3 -I - "$@" << 'PY'
import re
import sys

text = sys.argv[1].strip()
env = dict(arg.split("=", 1) for arg in sys.argv[2:])
TOKEN = re.compile(r'''\s*(?:
    \$(?P<var>[A-Za-z_][A-Za-z0-9_]*)
  | "(?P<str>[^"]*)"
  | /(?P<re>(?:[^/\\]|\\.)*)/
  | (?P<null>null)\b
  | (?P<op>==|!=|=~|!~|&&|\|\||\(|\))
)''', re.X)

toks, pos = [], 0
while pos < len(text):
    found = TOKEN.match(text, pos)
    if not found:
        sys.exit("rule_matches: cannot read: " + text[pos:])
    toks.append((found.lastgroup, found.group(found.lastgroup)))
    pos = found.end()


def peek():
    return toks[0] if toks else (None, None)


def take():
    if not toks:
        sys.exit("rule_matches: the expression ends early")
    return toks.pop(0)


def value():
    kind, word = take()
    if kind == "var":
        return env.get(word)
    if kind == "str":
        return word
    if kind == "null":
        return None
    sys.exit("rule_matches: expected a value, not " + repr(word))


def comparison():
    if peek() == ("op", "("):
        take()
        inner = either()
        if take() != ("op", ")"):
            sys.exit("rule_matches: a parenthesis is not closed")
        return inner
    left = value()
    kind, op = peek()
    if kind == "op" and op in ("==", "!="):
        take()
        return (left == value()) == (op == "==")
    if kind == "op" and op in ("=~", "!~"):
        take()
        kind, pattern = take()
        if kind != "re":
            sys.exit("rule_matches: expected a /pattern/ after " + op)
        # GitLab matches an unset variable as an empty string.
        return (re.search(pattern, left or "") is not None) == (op == "=~")
    # A variable by itself is true when it is set and not empty.
    return left not in (None, "")


def both():
    result = comparison()
    while peek() == ("op", "&&"):
        take()
        right = comparison()
        result = result and right
    return result


def either():
    result = both()
    while peek() == ("op", "||"):
        take()
        right = both()
        result = result or right
    return result


result = either()
if toks:
    sys.exit("rule_matches: unexpected " + repr(toks[0][1]))
print("yes" if result else "no")
PY
}

# Every file GitLab reads jobs from: the root file and what it includes.
ci_files() { printf '%s\n' "$ROOT_CONFIG" "${REPO_ROOT}"/.gitlab/ci/*.yml; }

# The top-level key a line starts, without quotes or a trailing comment, or
# nothing when the line starts none. Shared by the two readers below so that
# `"job":` and `job: # note` are read as the job they are.
# shellcheck disable=SC2016 # awk source, not shell
AWK_TOP_KEY='
  function top_key(line,   key) {
    if (line !~ /^[^ #-]/ || line !~ /:/) return ""
    key = line
    sub(/[ \t]+#.*$/, "", key)
    if (key !~ /:$/) return ""
    sub(/:$/, "", key)
    gsub(/^["\047]|["\047]$/, "", key)
    return key
  }
'

# "<job><TAB><entry>" for every entry of every `rules:` list a job or
# template declares, outside rules.yml: the entry's first line, without its
# dash. `workflow:rules` decides which pipelines exist, not which jobs they
# have, and is checked by itself below.
job_rule_entries() {
  local file
  while read -r file; do
    [ "$file" = "$RULES" ] && continue
    awk "$AWK_TOP_KEY"'
      /^[^ #-]/ { job = top_key($0); on = 0; next }
      /^  [^ #]/ { on = ($0 ~ /^  rules:[ \t]*(#.*)?$/ && job != "workflow"); next }
      on && /^    - / { sub(/^    - /, ""); print job "\t" $0 }
    ' "$file"
  done < <(ci_files)
}

# The jobs that have no `rules:` of their own and extend no template that
# has one. `extends` is read in its one-line forms (`.a` and `[.a, .b]`); a
# job that writes it as a multi-line list is reported here, which is a
# false alarm that names the job.
jobs_without_rules() {
  local files=()
  mapfile -t files < <(ci_files)
  awk "$AWK_TOP_KEY"'
    function has_rules(job,   n, i, list) {
      if (job in rules) return 1
      if (!(job in parents)) return 0
      n = split(parents[job], list, ",")
      for (i = 1; i <= n; i++) if (has_rules(list[i])) return 1
      return 0
    }
    /^[^ #-]/ { name = top_key($0); if (name != "") top[name] = 1; next }
    name != "" && /^  rules:[ \t]*(#.*)?$/ { rules[name] = 1 }
    name != "" && /^  extends: / {
      line = $0; sub(/^  extends: /, "", line); sub(/[ \t]+#.*$/, "", line)
      gsub(/[][ ]/, "", line)
      parents[name] = line
    }
    END {
      for (job in top) {
        if (job ~ /^\./ || job ~ /^(spec|variables|workflow|stages|default|include)$/) continue
        if (!has_rules(job)) print job
      }
    }
  ' "${files[@]}" | sort
}

# The jobs and templates that declare a `rules:` key of their own, outside
# rules.yml and `workflow`.
jobs_with_own_rules() {
  local file
  while read -r file; do
    [ "$file" = "$RULES" ] && continue
    awk "$AWK_TOP_KEY"'
      /^[^ #-]/ { job = top_key($0); next }
      /^  rules:[ \t]*(#.*)?$/ && job != "" && job != "workflow" { print job }
    ' "$file"
  done < <(ci_files) | sort
}

# `workflow:` in the root file, without comments: which pipelines exist and
# which of them a later push cancels.
workflow_block() {
  awk '
    /^[^ #]/ { on = ($0 == "workflow:"); next }
    on && !/^ *#/ && NF
  ' "$ROOT_CONFIG"
}

# GitHub's `/**` (any depth) is GitLab's `/**/*`.
for_gitlab() { sed 's|/\*\*$|/**/*|'; }

count() { printf '%s' "$1" | grep -c ''; }

for name in ruby typescript; do
  protects "rules.yml ${name} selects what ci.yml's ${name} filter selects"
  github="$(github_filter "$name")"
  gitlab="$(gitlab_list "$name")"
  assert_at_least "ci.yml ${name} filter extracted" 10 "$(count "$github")" "patterns"
  assert_at_least "rules.yml ${name} list extracted" 10 "$(count "$gitlab")" "patterns"
  if [ "$name" = ruby ]; then
    # GitHub's ruby filter is rules.yml's ruby and ruby-node together.
    assert_eq "rules.yml ruby and ruby-node are ci.yml's ruby filter with /** rewritten to /**/*" \
      "$(printf '%s\n' "$github" | for_gitlab | LC_ALL=C sort)" \
      "$(printf '%s\n%s\n' "$gitlab" "$(gitlab_list ruby-node)" | LC_ALL=C sort)"
  else
    assert_eq "rules.yml ${name} is ci.yml's filter with /** rewritten to /**/*" \
      "$(printf '%s\n' "$github" | for_gitlab)" "$gitlab"
  fi
done

protects "a JavaScript dependency bump runs the simple lane and the frontend build, and no other Ruby job"
assert_eq "rules.yml ruby-node is the two Node package files" "package.json
pnpm-lock.yaml" "$(gitlab_list ruby-node)"
assert_not_contains "rules.yml ruby has no Node package file" "package.json" "$(gitlab_list ruby)"
assert_eq "ruby-simple is ruby-lanes plus the ruby-node list" \
  "$(printf '%s\n%s\n' "$(gitlab_block .rules ruby-lanes)" 'changes: !reference [.changes, ruby-node]')" \
  "$(gitlab_block .rules ruby-simple)"

protects "rules.yml auth selects what .github/auth-paths.yml selects"
# The .github/ entries of auth-paths.yml select GitHub's own selection
# machinery and workflows. On GitLab that is the `ci` list, which the auth
# rule set also names.
github_auth="$(github_auth_paths | grep -v '^\.github/')"
gitlab_auth="$(gitlab_list auth)"
assert_at_least "auth-paths.yml auth list extracted" 30 "$(count "$github_auth")" "patterns"
assert_at_least "rules.yml auth list extracted" 30 "$(count "$gitlab_auth")" "patterns"
assert_eq "rules.yml auth is auth-paths.yml without .github/ entries, /** rewritten to /**/*" \
  "$(printf '%s\n' "$github_auth" | for_gitlab)" "$gitlab_auth"

protects "no GitLab list ends a pattern in /**, and each fits one rules:changes"
lists="$(block_names .changes)"
for name in ci ruby typescript auth; do
  assert_contains "rules.yml has the path list ${name}" "$name" "$lists"
done
# Every list, so one added for a new job is held to the same two limits.
while read -r name; do
  gitlab="$(gitlab_list "$name")"
  assert_at_least "rules.yml ${name} list extracted" 1 "$(count "$gitlab")" "patterns"
  assert_eq "rules.yml ${name} has no pattern ending in /**" "" \
    "$(printf '%s\n' "$gitlab" | grep '/\*\*$' || true)"
  n="$(count "$gitlab")"
  within=false
  [ "$n" -le 50 ] && within=true
  assert_eq "rules.yml ${name} has at most 50 patterns (it has ${n})" true "$within"
done <<< "$lists"

protects "a change to the pipeline or the commands its jobs call selects the lane jobs (plan §4.4)"
ci_list="$(gitlab_list ci)"
for path in .gitlab-ci.yml .gitlab/ci/rules.yml .gitlab/ci/ruby.yml 'tools/ci/**/*' bin/ci; do
  assert_contains "rules.yml ci lists ${path}" "$path" "$ci_list"
done

protects "each job file selects either every path-selected job or, when no other file uses it, all of its own"
# A file in no list would select nothing: a change to it would merge without
# one run of the jobs it changes.
assert_not_contains "the ci list has no pattern for the whole directory" '.gitlab/ci/*' "$ci_list"
ci_files="$(cd "$REPO_ROOT" && git ls-files -- '.gitlab/ci/*')"
assert_at_least "files under .gitlab/ci" 10 "$(count "$ci_files")" "files"
own_files=''
while read -r file; do
  in_lists=''
  while read -r name; do
    grep -qxF -- "$file" <<< "$(gitlab_list "$name")" && in_lists="${in_lists:+${in_lists} }${name}"
  done <<< "$lists"
  assert_eq "${file} is in one path list (${in_lists:-none})" 1 "$(printf '%s' "$in_lists" | wc -w | tr -d ' ')"
  [ "$in_lists" = ci ] || own_files="${own_files}${file} ${in_lists}"$'\n'
done <<< "$ci_files"
assert_eq "the files with a list of their own" "\
.gitlab/ci/acme.yml acme-jobs
.gitlab/ci/e2e.yml browser-jobs
.gitlab/ci/images.yml image-jobs
.gitlab/ci/release.yml release-jobs
.gitlab/ci/smoke.yml install-lanes" "$(printf '%s' "$own_files" | sort)"

# The text of a config file without its comments.
uncommented() { sed -E '/^ *#/d; s/ #.*$//' "$@"; }
while read -r file list; do
  # What the file defines: jobs and templates.
  defined="$(grep -oE '^\.?[a-z][a-z0-9-]*:' "${REPO_ROOT}/${file}" | tr -d ':')"
  assert_at_least "${file} defines jobs" 1 "$(count "$defined")" "keys"
  others=()
  while read -r other; do
    [ "$other" = "$file" ] || others+=("${REPO_ROOT}/${other}")
  done <<< ".gitlab-ci.yml
${ci_files}"
  # In a variable, not a pipe: `grep -q` stops at the first match, and under
  # pipefail the writer's SIGPIPE would turn that match into a failure.
  others_text="$(uncommented "${others[@]}")"
  used=''
  while read -r key; do
    # A use is a value (extends:, needs:, job:, a list item, or the first
    # item of a !reference), not a key. The rule sets and path lists of
    # rules.yml have names of their own and are not job names.
    name="${key//./[.]}"
    grep -qE "(extends|needs|job|dependencies): *(\\[.*[ ,[])?${name}([], ]|\$)|^ +- (job: )?${name}\$|!reference \\[${name}[],]" <<< "$others_text" &&
      used="${used:+${used} }${key}"
  done <<< "$defined"
  assert_eq "no other file uses a job or template of ${file}" "" "$used"
  # Each rule set that selects one of the file's jobs by path selects it for
  # a change to the file. A set with no path list has no path to miss.
  sets="$(uncommented "${REPO_ROOT}/${file}" | grep -oE '!reference \[\.rules, [a-z0-9-]+\]' | sed -E 's/.*, ([a-z0-9-]+)\]/\1/' | sort -u)"
  while read -r set; do
    [ -n "$set" ] || continue
    gitlab_set="$(awk -v key="  ${set}:" '/^[^ #]/ { top = ($0 == ".rules:") } top && $0 == key { on = 1; next } on && /^ {0,2}[^ #]/ { exit } on' "$RULES")"
    case "$gitlab_set" in *'[.changes, ci]'*) ;; *) continue ;; esac
    assert_contains "${set}, which ${file} uses, names ${list}" "changes: !reference [.changes, ${list}]" "$gitlab_set"
  done <<< "$sets"
done <<< "$(printf '%s' "$own_files" | sort)"

protects "the smoke-lane job is selected by all three lists"
for name in ci ruby typescript; do
  assert_contains "smoke-lane has a rule for ${name}" \
    "- changes: !reference [.changes, ${name}]" "$(gitlab_job "$RUBY_JOBS" smoke-lane)"
done

protects "the rule sets name the lists they are documented to use"
ruby_rules="$(gitlab_block .rules ruby-lanes)"
auth_rules="$(gitlab_block .rules auth-lanes)"
nightly_rules="$(gitlab_block .rules nightly-lanes)"
for name in ci ruby; do
  assert_contains "ruby-lanes has a rule for ${name}" "changes: !reference [.changes, ${name}]" "$ruby_rules"
done
for name in ci auth; do
  assert_contains "auth-lanes has a rule for ${name}" "changes: !reference [.changes, ${name}]" "$auth_rules"
done
assert_not_contains "no path selects the billing configurations" "changes:" "$nightly_rules"
# The push rule is two lines. Without its second line the auth lanes would
# run on every push to main and develop, whatever it changed. A promotion's
# pipeline takes the same rule (below), so the line limits it there too.
assert_eq "auth-lanes' push rule is limited to Ruby changes" \
  "      changes: !reference [.changes, ruby]" \
  "$(awk '$0 == "  auth-lanes:" { on = 1; next } on && /^ {0,2}[^ ]/ { exit } on' "$RULES" |
    grep -A1 -F 'CI_PIPELINE_SOURCE == "push"' | tail -n 1)"
# shellcheck disable=SC2016 # GitLab CI variables, matched as rules.yml writes them
{
  assert_contains "auth-lanes reads the ci:auth label" \
    '$CI_MERGE_REQUEST_LABELS =~ /(^|,)ci:auth(,|$)/' "$auth_rules"
  assert_contains "auth-lanes has a rule for pushes" '$CI_PIPELINE_SOURCE == "push"' "$auth_rules"
  assert_contains "the billing configurations run in scheduled and manual pipelines" \
    '$CI_PIPELINE_SOURCE =~ /^(schedule|web|api)$/' "$nightly_rules"
  assert_contains "the billing configurations run in tag pipelines" '$CI_COMMIT_TAG' "$nightly_rules"
}

protects "a pipeline schedule selects its set through the schedule input"
root_config="$(cat "$ROOT_CONFIG")"
assert_contains ".gitlab-ci.yml declares the schedule input's values" \
  "      options: ['none', 'nightly', 'weekly']" "$root_config"
# Merge request, push and tag pipelines cannot set an input and get this.
assert_contains "the schedule input defaults to none" "      default: 'none'" "$root_config"
# shellcheck disable=SC2016 # GitLab's input interpolation, matched as written
assert_contains "jobs read the input through PIPELINE_SCHEDULE" \
  '  PIPELINE_SCHEDULE: $[[ inputs.schedule ]]' "$root_config"

protects "the weekly pipeline runs the weekly set and nothing else"
sets="$(rule_set_names)"
for name in not-weekly not-nightly not-draft full-suite draft-gate unscheduled ruby-lanes auth-lanes nightly-lanes nightly-only weekly container-e2e-checks; do
  assert_contains "rules.yml has the rule set ${name}" "$name" "$sets"
done
# shellcheck disable=SC2016 # GitLab CI variables, matched as rules.yml writes them
{
  assert_contains "not-weekly matches the weekly pipeline" \
    '$PIPELINE_SCHEDULE == "weekly"' "$(gitlab_block .rules not-weekly)"
  assert_eq "not-weekly keeps the job out of it" "      when: never" \
    "$(awk '$0 == "  not-weekly:" { on = 1; next } on && /^      / { print; exit }' "$RULES")"
  # The nightly pipeline runs the weekly set too (Dec 15 2026): the install
  # and boot lanes and the register scan are environment checks, which no
  # merge request runs by itself any more.
  assert_eq "weekly matches the nightly and the weekly pipeline" \
    "    - if: '\$PIPELINE_SCHEDULE =~ /^(nightly|weekly)\$/'" \
    "$(grep -A1 '^  weekly:$' "$RULES" | tail -n 1)"
  assert_contains "nightly-only matches the nightly pipeline" \
    '$PIPELINE_SCHEDULE == "nightly"' "$(gitlab_block .rules nightly-only)"
}
while read -r name; do
  case "$name" in not-weekly | not-nightly | not-draft | full-suite | nightly-only | weekly | published-images) continue ;; esac
  assert_eq "rule set ${name} starts with not-weekly" \
    "!reference [.rules, not-weekly]" "$(gitlab_block .rules "$name" | head -n 1)"
done <<< "$sets"
assert_eq "every job has rules, its own or its template's" "" "$(jobs_without_rules)"
# `rules: []` and other one-line forms are not read by the checks here, and
# an empty list removes the job from every pipeline.
inline_rules="$(ci_files | while read -r file; do grep -Hn '^ *rules: *[^ #]' "$file"; done || true)"
assert_eq "no rules list is written on one line" "" "$inline_rules"

protects "a rule entry without a condition matches every pipeline: only the unscheduled set has one, and a job that uses unscheduled has no other rule"
# An entry is a reference to a rule set or starts with a condition. A bare
# `when:` added to a list, or to a rule set, would put the job in every merge
# request and push pipeline whatever changed.
entry_pattern='^(!reference \[\.rules, [a-z0-9-]+\]|if: .+|changes:( .+)?|exists:( .+)?)$'
assert_eq "the unscheduled set is not-weekly and not-nightly, then every pipeline" "\
!reference [.rules, not-weekly]
!reference [.rules, not-nightly]
when: on_success" "$(gitlab_block .rules unscheduled)"
# A reference to unscheduled is the same catch-all, one step removed.
always_ref='!reference [.rules, unscheduled]'
while read -r name; do
  [ "$name" = unscheduled ] && continue
  set_entries="$(gitlab_block .rules "$name")"
  while IFS= read -r entry; do
    assert_matches "rule set ${name}: entry has a condition" "$entry_pattern" "$entry"
  done <<< "$set_entries"
  assert_not_contains "rule set ${name} does not include unscheduled" "$always_ref" "$set_entries"
done <<< "$sets"
# One condition each: a second entry would widen or narrow every job that
# uses the set.
for name in not-weekly not-nightly nightly-only weekly published-images; do
  assert_eq "rule set ${name} has one entry" 1 "$(count "$(gitlab_block .rules "$name")")"
done
entries="$(job_rule_entries)"
assert_at_least "job rule entries found" 12 "$(count "$entries")" "entries"
# A list this suite cannot read (written at another indentation, say) would
# pass every check on its entries by having none.
assert_eq "the entries of every rules list were read" "$(jobs_with_own_rules)" \
  "$(printf '%s\n' "$entries" | cut -f1 | sort -u)"
while IFS=$'\t' read -r job entry; do
  assert_matches "${job}: rule entry has a condition" "$entry_pattern" "$entry"
done <<< "$entries"
# The first entry of each job's rules.
first_entries="$(printf '%s\n' "$entries" | awk -F'\t' '!($1 in seen) { seen[$1] = 1; print }')"
while IFS=$'\t' read -r job entry; do
  assert_matches "${job}: rules start with a rule set" '^!reference \[\.rules, [a-z0-9-]+\]$' "$entry"
done <<< "$first_entries"
while read -r job; do
  assert_eq "${job}: unscheduled is its only rule" 1 \
    "$(printf '%s\n' "$entries" | awk -F'\t' -v job="$job" '$1 == job' | grep -c '')"
done <<< "$(printf '%s\n' "$entries" | awk -F'\t' -v ref="$always_ref" '$2 == ref { print $1 }' | sort -u)"

protects "the jobs with no selection of their own run in every pipeline but the two scheduled ones, and the path-selected ones are kept out of the weekly one"
first_entry_of() { printf '%s\n' "$first_entries" | awk -F'\t' -v job="$1" '$1 == job { print $2 }'; }
assert_eq ".lint-python uses unscheduled" '!reference [.rules, unscheduled]' "$(first_entry_of .lint-python)"
# Two static-analysis jobs read one part of the tree. In a merge request
# they run on their own list or the ci list; in every other unscheduled
# pipeline they run whatever changed. bundler-audit is below.
for pair in shell-lint:lint-shell:shell-lint logship:lint-logship:logship; do
  IFS=: read -r job set list <<< "$pair"
  assert_eq "${job} uses ${set} and nothing else" "!reference [.rules, ${set}]" \
    "$(printf '%s\n' "$entries" | awk -F'\t' -v job="$job" '$1 == job { print $2 }')"
  # gitlab_block strips one quote at each end of an entry, hence the if: line.
  assert_eq "rule set ${set}: outside merge requests always, in one on its paths" "\
!reference [.rules, not-weekly]
!reference [.rules, not-nightly]
if: '\$CI_PIPELINE_SOURCE != \"merge_request_event\"
changes: !reference [.changes, ci]
changes: !reference [.changes, ${list}]" "$(gitlab_block .rules "$set")"
done

protects "a gem advisory fails the pipelines that can act on it, and is a warning in the ones that only met it"
assert_eq "bundler-audit uses lint-gems and nothing else" "!reference [.rules, lint-gems]" \
  "$(printf '%s\n' "$entries" | awk -F'\t' '$1 == "bundler-audit" { print $2 }')"
assert_eq "rule set lint-gems, as written" "\
    - !reference [.rules, not-weekly]
    - if: '\$PIPELINE_SCHEDULE == \"nightly\"'
    - if: '\$CI_COMMIT_BRANCH == \"develop\"'
      allow_failure: true
    - if: '\$CI_PIPELINE_SOURCE != \"merge_request_event\"'
    - changes: !reference [.changes, gems]
    - changes: !reference [.changes, ci]
      allow_failure: true" \
  "$(awk '$0 == "  lint-gems:" { on = 1; next } on && /^ {0,2}[^ ]/ { exit } on' "$RULES")"
# What a failed audit does in one pipeline: the first `if:` that matches
# decides, and then whether the line after it is `allow_failure: true`. A
# merge request pipeline matches none of the conditions, only path lists.
audit_failure() { # [NAME=value...]
  local line condition=""
  while IFS= read -r line; do
    case "$line" in
      "    - if: "*)
        [ -n "$condition" ] && echo fails && return
        condition="${line#"    - if: '"}"
        [ "$(rule_matches "${condition%"'"}" "$@")" = yes ] || condition=""
        ;;
      "      allow_failure: true") [ -n "$condition" ] && echo warns && return ;;
      *) [ -n "$condition" ] && echo fails && return ;;
    esac
  done < <(awk '$0 == "  lint-gems:" { on = 1; next } on && /^ {0,2}[^ ]/ { exit } on' "$RULES")
  echo "by path"
}
assert_eq "a push to develop: a warning" warns \
  "$(audit_failure CI_PIPELINE_SOURCE=push CI_COMMIT_BRANCH=develop PIPELINE_SCHEDULE=none)"
assert_eq "a manual pipeline on develop: a warning" warns \
  "$(audit_failure CI_PIPELINE_SOURCE=web CI_COMMIT_BRANCH=develop PIPELINE_SCHEDULE=none)"
assert_eq "the nightly pipeline, which runs on develop: a failure" fails \
  "$(audit_failure CI_PIPELINE_SOURCE=schedule CI_COMMIT_BRANCH=develop PIPELINE_SCHEDULE=nightly)"
assert_eq "a push to main: a failure" fails \
  "$(audit_failure CI_PIPELINE_SOURCE=push CI_COMMIT_BRANCH=main PIPELINE_SCHEDULE=none)"
assert_eq "a release tag: a failure" fails \
  "$(audit_failure CI_PIPELINE_SOURCE=push CI_COMMIT_TAG=v1.2.3 PIPELINE_SCHEDULE=none)"
assert_eq "a merge request: decided by what it changes" "by path" \
  "$(audit_failure CI_PIPELINE_SOURCE=merge_request_event CI_MERGE_REQUEST_SOURCE_BRANCH_NAME=fix/topic PIPELINE_SCHEDULE=none)"
assert_not_contains "the job itself does not allow its failure, which would cover every pipeline" "allow_failure" \
  "$(gitlab_job "${REPO_ROOT}/.gitlab/ci/lint.yml" bundler-audit)"
assert_eq "compose-quick-start starts with not-weekly" '!reference [.rules, not-weekly]' "$(first_entry_of compose-quick-start)"
# smoke-lane is in the test stage, so not-draft comes first (see below).
assert_eq "smoke-lane starts with not-draft, then not-weekly" "\
!reference [.rules, not-draft]
!reference [.rules, not-weekly]" "$(printf '%s\n' "$entries" | awk -F'\t' '$1 == "smoke-lane" { print $2 }' | head -n 2)"

protects "the nightly pipeline runs what GitHub's scheduled workflows run and the environment checks, and no other job from a workflow that has no schedule"
# rules:changes is true in a scheduled pipeline, so without this entry the
# nightly ran jobs that no GitHub schedule runs: the static-analysis jobs,
# the quick-start check and the config and derive gates. bundler-audit runs
# there on purpose since Dec 23 2026 (above). The environment
# checks run there on purpose since Dec 15 2026: container e2e (its own
# set, in images.yml), the install and boot lanes and the register scan (the
# weekly set).
# shellcheck disable=SC2016 # GitLab CI variables, matched as rules.yml writes them
assert_contains "not-nightly matches the nightly pipeline" \
  '$PIPELINE_SCHEDULE == "nightly"' "$(gitlab_block .rules not-nightly)"
assert_eq "not-nightly keeps the job out of it" "      when: never" \
  "$(awk '$0 == "  not-nightly:" { on = 1; next } on && /^      / { print; exit }' "$RULES")"
not_nightly_ref='!reference [.rules, not-nightly]'
not_nightly_sets="$(while read -r name; do
  gitlab_block .rules "$name" | grep -xF -- "$not_nightly_ref" > /dev/null && printf '%s\n' "$name"
done <<< "$sets")"
assert_eq "the rule sets kept out of the nightly" "\
config-validate
lint-logship
lint-shell
resolved-derive-gate
unscheduled
validate-register" "$(printf '%s\n' "$not_nightly_sets" | sort)"
while read -r name; do
  assert_eq "rule set ${name}: not-nightly follows not-weekly" "$not_nightly_ref" \
    "$(gitlab_block .rules "$name" | sed -n 2p)"
done <<< "$not_nightly_sets"
assert_eq "compose-quick-start: not-nightly follows not-weekly" "$not_nightly_ref" \
  "$(printf '%s\n' "$entries" | awk -F'\t' '$1 == "compose-quick-start" { print $2 }' | sed -n 2p)"
# The workflows those sets come from. validate-register.yml has a schedule:
# the weekly register scan, which the weekly set runs here, in the nightly
# and the weekly pipeline.
for workflow in static-analysis.yml validate-config.yml resolved-derive-gate.yml compose-smoke.yml; do
  assert_eq "${workflow} has no nightly schedule" "" \
    "$(grep -E "^ *- cron: '[0-9]+ [0-9]+ \* \* \*'" "${REPO_ROOT}/.github/workflows/${workflow}" || true)"
done
# not-nightly ends a job's rules in the nightly pipeline. A set that follows
# one of these in a job's list would never be reached there.
while IFS=$'\t' read -r job entry; do
  set_name="$(printf '%s' "$entry" | sed -n 's/^!reference \[\.rules, \([a-z0-9-]*\)\]$/\1/p')"
  [ -n "$set_name" ] || continue
  grep -qxF -- "$set_name" <<< "$not_nightly_sets" || continue
  assert_eq "${job}: ${set_name} is the last of its rules" "$entry" \
    "$(printf '%s\n' "$entries" | awk -F'\t' -v job="$job" '$1 == job { last = $2 } END { print last }')"
done <<< "$entries"

protects "the Vitest job is selected as GitHub's typescript-unit job is, and by a change to its own runner: a change to Ruby or to documents alone does not run it"
# It is the longest job a documents-only merge request would run, and it runs
# on a medium runner. The runner under ci/typescript-pilot/ is in neither the
# typescript list nor the ci list: without an entry of its own, a change to
# run.py or to its tests would merge without the job that runs them.
assert_eq "typescript-pilot's rules are full-suite, the typescript-checks set, then one path list" "\
!reference [.rules, full-suite]
!reference [.rules, typescript-checks]
changes:" "$(printf '%s\n' "$entries" | awk -F'\t' '$1 == "typescript-pilot" { print $2 }')"
assert_eq "that list is the job's own runner directory" "        - ci/typescript-pilot/**/*" \
  "$(gitlab_job "$ROOT_CONFIG" typescript-pilot | awk '$0 == "    - changes:" { on = 1; next } on && /^        - / { print; next } on { exit }')"
assert_eq "the runner directory holds the command the job runs" "ci/typescript-pilot/run.py" \
  "$(git -C "$REPO_ROOT" ls-files -- ci/typescript-pilot/run.py)"

protects "amd64-only jobs follow their runner class and exclude ARM64 on mixed fleets"
hosted="$(gitlab_job "$RULES" .amd64)"
overrides="$(gitlab_job "$ROOT_CONFIG" include)"
for class in light light_docker medium; do
  runner="\$RUNNER_${class^^}"
  assert_contains "hosted ${class} runners need only their class tag" "  ${class}: [$runner]" "$hosted"
  assert_contains "self-managed ${class} runners must also match the architecture" \
    "      class: ${class}
      tags: [$runner, \$RUNNER_AMD64]" "$overrides"
done
assert_eq "amd64.yml overrides one of those classes" "      options: [light, light_docker, medium]" \
  "$(grep -E '^ +options:' "${REPO_ROOT}/.gitlab/ci/amd64.yml")"
# shellcheck disable=SC2016 # GitLab CI variables, matched as .gitlab-ci.yml writes them
for class in light light_docker medium; do
  assert_contains "the ${class} override is read only for a self-managed class tag" \
    "      - if: '\$RUNNER_${class^^} && \$RUNNER_${class^^} !~ /^saas-linux-.*-amd64\$/'" "$overrides"
done
assert_contains "acme-pebble selects amd64 in the light class" "  tags: !reference [.amd64, light]" \
  "$(gitlab_job "${REPO_ROOT}/.gitlab/ci/acme.yml" acme-pebble)"
pilot="$(gitlab_job "$ROOT_CONFIG" typescript-pilot)"
assert_contains "typescript-pilot selects amd64 in the medium class" "  tags: !reference [.amd64, medium]" "$pilot"
assert_contains "the pilot reports the medium class override" "    PILOT_RESOURCE_CLASS: \$RUNNER_MEDIUM" "$pilot"

protects "the long auth lanes are heavy jobs unless RUNNER_HEAVY_LONG names other runners"
assert_contains "by default the long class is the heavy class" "  long: [\$RUNNER_HEAVY]" "$(gitlab_job "$RULES" .heavy)"
assert_contains "the override names RUNNER_HEAVY_LONG" "  long: [\$RUNNER_HEAVY_LONG]" \
  "$(gitlab_job "${REPO_ROOT}/.gitlab/ci/heavy-long.yml" .heavy)"
assert_contains "the override is read only when RUNNER_HEAVY_LONG is set" "\
  - local: .gitlab/ci/heavy-long.yml
    rules:
      - if: '\$RUNNER_HEAVY_LONG'" "$overrides"
assert_contains "ruby-auth-lanes takes the long class" "  tags: !reference [.heavy, long]" \
  "$(gitlab_job "${REPO_ROOT}/.gitlab/ci/ruby.yml" ruby-auth-lanes)"

protects "which pipelines exist, and that a later push cancels neither a release tag's pipeline nor a scheduled one"
# The nightly is the only run of the billing configurations on a branch, and
# GitHub's image publish waits for a tag's pipeline: neither may be cancelled
# by the next merge.
assert_eq "workflow rules" "\
  rules:
    - if: '\$CI_PIPELINE_SOURCE == \"merge_request_event\" && \$CI_MERGE_REQUEST_EVENT_TYPE == \"merge_train\"'
      auto_cancel:
        on_new_commit: none
    - if: '\$CI_PIPELINE_SOURCE == \"merge_request_event\" && \$CI_MERGE_REQUEST_SOURCE_BRANCH_NAME == \"develop\"'
      auto_cancel:
        on_new_commit: none
    - if: '\$CI_PIPELINE_SOURCE == \"merge_request_event\"'
    - if: '\$CI_PIPELINE_SOURCE == \"push\" && \$CI_COMMIT_BRANCH == \"develop\" && \$CI_OPEN_MERGE_REQUESTS'
      when: never
    - if: '\$CI_PIPELINE_SOURCE == \"push\" && \$CI_COMMIT_BRANCH == \"main\"'
      auto_cancel:
        on_new_commit: none
    - if: '\$CI_PIPELINE_SOURCE == \"push\" && \$CI_COMMIT_BRANCH == \"develop\"'
      auto_cancel:
        on_new_commit: conservative
    - if: '\$CI_PIPELINE_SOURCE == \"push\" && \$CI_COMMIT_TAG =~ /^v/'
      auto_cancel:
        on_new_commit: none
    - if: '\$CI_PIPELINE_SOURCE == \"schedule\"'
      auto_cancel:
        on_new_commit: none
    - if: '\$CI_PIPELINE_SOURCE =~ /^(web|api)\$/'
    - when: never
  auto_cancel:
    on_new_commit: interruptible" "$(workflow_block)"

protects "a draft runs the lint and build stages, and a ready merge request also gets the test and e2e jobs before it merges: in its own pipeline while merge trains are off, in the merge train while they are on"
# The test, e2e and smoke jobs that a merge request pipeline can select list
# not-draft or full-suite first; no lint or build job lists either. A job
# added to those stages without one would run in every merge request's
# pipeline, drafts included, and queue on the runners.
#
# Merge trains are a project setting, which a pipeline cannot read. The
# MERGE_TRAINS variable in .gitlab-ci.yml says which state the rules are in.
# While it is off there is no train pipeline, and a ready merge request's
# own pipeline is the only run of the test and e2e jobs before the merge. A
# full-suite entry that removed them there would leave lint, build and the
# smoke lane as everything a merge is tested with.
assert_eq ".gitlab-ci.yml records that merge trains are off" "  MERGE_TRAINS: 'off'" \
  "$(grep -E '^  MERGE_TRAINS:' "$ROOT_CONFIG")"

# The documents that say how to merge cover both states. Each sends its
# reader to the project setting, and the two with the full procedure name the
# variable that the rules read in its place. A document that states one
# state as the rule is wrong each time the setting changes.
names() { # <text> <file under the repository root>
  if grep -qF -- "$1" "${REPO_ROOT}/$2"; then echo yes; else echo no; fi
}
for doc in CONTRIBUTING.md AGENTS.md .agents/skills/merge/SKILL.md .agents/skills/mr-review-round/SKILL.md; do
  assert_eq "${doc} sends its reader to the merge trains setting" \
    yes "$(names merge_trains_enabled "$doc")"
done
for doc in CONTRIBUTING.md .agents/skills/merge/SKILL.md; do
  assert_eq "${doc} names the variable the rules read" yes "$(names MERGE_TRAINS "$doc")"
done

# What a tier entry does with a job in one pipeline: "left out" when the
# entry matches, "kept" when it does not and the job's own rule set decides.
tier() { # <rule set> [NAME=value...]
  local name="$1"
  shift
  case "$(rule_matches "$(rule_if "$name")" "$@")" in
    yes) echo "left out" ;;
    no) echo "kept" ;;
    *) echo "not evaluated" ;;
  esac
}
# A merge request with no labels may leave CI_MERGE_REQUEST_LABELS unset,
# and CI_MERGE_REQUEST_DRAFT is set only for a draft.
ready=(CI_PIPELINE_SOURCE=merge_request_event CI_MERGE_REQUEST_EVENT_TYPE=merged_result)
draft=("${ready[@]}" CI_MERGE_REQUEST_DRAFT=true)
train=(CI_PIPELINE_SOURCE=merge_request_event CI_MERGE_REQUEST_EVENT_TYPE=merge_train)
full_label=CI_MERGE_REQUEST_LABELS=bug,ci:full

assert_eq "trains off: a ready merge request's pipeline runs the full set" \
  "kept" "$(tier full-suite "${ready[@]}" MERGE_TRAINS=off)"
assert_eq "trains off: a ready merge request with other labels runs it too" \
  "kept" "$(tier full-suite "${ready[@]}" MERGE_TRAINS=off CI_MERGE_REQUEST_LABELS=bug)"
assert_eq "trains off: a draft's pipeline does not run the full set" \
  "left out" "$(tier full-suite "${draft[@]}" MERGE_TRAINS=off)"
assert_eq "trains off: a draft with the ci:full label runs it" \
  "kept" "$(tier full-suite "${draft[@]}" MERGE_TRAINS=off "$full_label")"
assert_eq "trains on: a ready merge request's own pipeline leaves the full set to the train" \
  "left out" "$(tier full-suite "${ready[@]}" MERGE_TRAINS=on)"
assert_eq "trains on: a draft's pipeline does not run the full set" \
  "left out" "$(tier full-suite "${draft[@]}" MERGE_TRAINS=on)"
assert_eq "trains on: the train pipeline runs the full set" \
  "kept" "$(tier full-suite "${train[@]}" MERGE_TRAINS=on)"
for labels in ci:full ci:full,bug bug,ci:full bug,ci:full,docs; do
  assert_eq "trains on: the label list ${labels} runs the full set before the train" \
    "kept" "$(tier full-suite "${ready[@]}" MERGE_TRAINS=on "CI_MERGE_REQUEST_LABELS=${labels}")"
done
for labels in bug ci:fuller not-ci:full ci:auth; do
  assert_eq "trains on: the label list ${labels} is not the ci:full label" \
    "left out" "$(tier full-suite "${ready[@]}" MERGE_TRAINS=on "CI_MERGE_REQUEST_LABELS=${labels}")"
done
# Only the value "on" hands the full set to the train. A missing variable or
# a value the entry does not know costs runner time, not coverage.
assert_eq "no train state: a ready merge request's pipeline runs the full set" \
  "kept" "$(tier full-suite "${ready[@]}")"
for state in true ON enabled ''; do
  assert_eq "train state '${state}': a ready merge request's pipeline runs the full set" \
    "kept" "$(tier full-suite "${ready[@]}" "MERGE_TRAINS=${state}")"
done
# A promotion: develop is the source branch of an open merge request. The
# workflow rules then create no branch pipeline for a push to develop, so
# the promotion's merge request pipeline is the only pipeline a merge into
# develop gets. It has to run the test and e2e jobs whether the promotion is
# a draft or ready and whichever state the trains are in, or develop goes
# untested for as long as the promotion is open.
# shellcheck disable=SC2016 # GitLab CI variables, matched as .gitlab-ci.yml writes them
assert_contains "the workflow creates no branch pipeline for develop while it has an open merge request" \
  '$CI_PIPELINE_SOURCE == "push" && $CI_COMMIT_BRANCH == "develop" && $CI_OPEN_MERGE_REQUESTS' "$(workflow_block)"
promotion=CI_MERGE_REQUEST_SOURCE_BRANCH_NAME=develop
for state in off on; do
  assert_eq "trains ${state}: a draft promotion's pipeline runs the full set" \
    "kept" "$(tier full-suite "${draft[@]}" "$promotion" "MERGE_TRAINS=${state}")"
  assert_eq "trains ${state}: a ready promotion's pipeline runs the full set" \
    "kept" "$(tier full-suite "${ready[@]}" "$promotion" "MERGE_TRAINS=${state}")"
done
for branch in develop-next feature/develop redevelop; do
  assert_eq "a draft from ${branch} is not a promotion" "left out" \
    "$(tier full-suite "${draft[@]}" "CI_MERGE_REQUEST_SOURCE_BRANCH_NAME=${branch}" MERGE_TRAINS=off)"
  assert_eq "trains on: a ready merge request from ${branch} is not a promotion" "left out" \
    "$(tier full-suite "${ready[@]}" "CI_MERGE_REQUEST_SOURCE_BRANCH_NAME=${branch}" MERGE_TRAINS=on)"
done
assert_eq "not-draft leaves a job out of a draft's pipeline" "left out" "$(tier not-draft "${draft[@]}")"
assert_eq "not-draft keeps a job in a ready merge request's pipeline" "kept" "$(tier not-draft "${ready[@]}")"
assert_eq "not-draft keeps a job in the train pipeline" "kept" "$(tier not-draft "${train[@]}")"
# Push, tag, schedule, web and API pipelines have no merge request.
for source in push schedule web api; do
  for name in not-draft full-suite; do
    for state in off on; do
      assert_eq "${name} keeps a job in a ${source} pipeline, trains ${state}" \
        "kept" "$(tier "$name" "CI_PIPELINE_SOURCE=${source}" "MERGE_TRAINS=${state}")"
    done
  done
done
for name in not-draft full-suite; do
  assert_eq "${name} keeps the job out of it" "      when: never" \
    "$(awk -v key="  ${name}:" '$0 == key { on = 1; next } on && /^      / { print; exit }' "$RULES")"
  assert_eq "rule set ${name} has one entry" 1 "$(count "$(gitlab_block .rules "$name")")"
done

protects "a merge request cannot merge on the partial pipeline of its draft: that pipeline is blocked, never passed"
# Marking a merge request ready starts no pipeline, so its latest pipeline
# is still the draft's. The project requires a successful one to merge. The
# draft-gate job is manual and may not fail, which leaves the pipeline
# blocked. It belongs in exactly the draft pipelines that full-suite takes
# the test and e2e jobs out of while trains are off: in one more it blocks a
# pipeline that ran everything, in one less lint and build are enough.
gate() { rule_matches "$(rule_if draft-gate)" "$@"; }
for labels in '' CI_MERGE_REQUEST_LABELS=bug CI_MERGE_REQUEST_LABELS=ci:auth "$full_label"; do
  for branch in fix/topic develop-next develop; do
    vars=(MERGE_TRAINS=off "CI_MERGE_REQUEST_SOURCE_BRANCH_NAME=${branch}")
    if [ -n "$labels" ]; then vars+=("$labels"); fi
    expected=no
    if [ "$(tier full-suite "${draft[@]}" "${vars[@]}")" = "left out" ]; then expected=yes; fi
    assert_eq "a draft from ${branch} (${labels:-no labels}) is blocked when it lacks the full set" \
      "$expected" "$(gate "${draft[@]}" "${vars[@]}")"
    assert_eq "a ready merge request from ${branch} (${labels:-no labels}) is not blocked" \
      no "$(gate "${ready[@]}" "${vars[@]}")"
  done
done
# The loop compares two rules. These say what the answers have to be.
assert_eq "trains off: a draft's pipeline is blocked" yes "$(gate "${draft[@]}" MERGE_TRAINS=off)"
assert_eq "no train state: a draft's pipeline is blocked" yes "$(gate "${draft[@]}")"
assert_eq "a draft with the ci:full label is not blocked" no "$(gate "${draft[@]}" MERGE_TRAINS=off "$full_label")"
assert_eq "a draft promotion is not blocked" no "$(gate "${draft[@]}" MERGE_TRAINS=off "$promotion")"
assert_eq "trains on: a draft's pipeline is not blocked, the train runs the full set" no \
  "$(gate "${draft[@]}" MERGE_TRAINS=on)"
assert_eq "a train pipeline is not blocked" no "$(gate "${train[@]}" MERGE_TRAINS=off)"
for source in push schedule web api; do
  assert_eq "a ${source} pipeline is not blocked" no "$(gate "CI_PIPELINE_SOURCE=${source}" MERGE_TRAINS=off)"
done
assert_eq "draft-gate is manual and blocks: allow_failure is false" "\
      when: manual
      allow_failure: false" \
  "$(awk '$0 == "  draft-gate:" { on = 1; next } on && /^ {0,2}[^ ]/ { exit } on && /^      /' "$RULES")"
gate_job="$(gitlab_job "$ROOT_CONFIG" draft-gate)"
assert_eq "the draft-gate job uses that set and nothing else" "!reference [.rules, draft-gate]" \
  "$(printf '%s\n' "$entries" | awk -F'\t' '$1 == "draft-gate" { print $2 }')"
assert_contains "draft-gate is in a stage a draft's pipeline has" "  stage: build" "$gate_job"
assert_not_contains "the job does not allow its own failure" "allow_failure" "$gate_job"
assert_eq "started by hand, draft-gate fails" "    - exit 1" "$(printf '%s\n' "$gate_job" | grep '^    - ' | tail -n 1)"
for doc in CONTRIBUTING.md .agents/skills/merge/SKILL.md; do
  assert_eq "${doc} names the draft-gate job" yes "$(names draft-gate "$doc")"
done

protects "each merge into develop gets a complete pipeline while a promotion is open: the next merge does not cancel the promotion's run"
# The next merge into develop creates a new pipeline for the promotion. If
# it cancelled the one still running, a failure could come from any merge
# since the last run that finished. A push to develop is different: its
# pipeline can be cancelled until its browser suites start (below).
#
# What the workflow rules do with one pipeline: "no pipeline" when the first
# rule that matches has `when: never`, else the on_new_commit value that
# applies to it, the rule's own or the workflow default.
workflow_on_new_commit() { # [NAME=value...]
  local line expression matched=no result=''
  while IFS= read -r line; do
    case "$line" in
      "    - if: '"*)
        if [ "$matched" = yes ]; then break; fi
        expression="${line#"    - if: '"}"
        if [ "$(rule_matches "${expression%\'}" "$@")" = yes ]; then matched=yes; fi
        ;;
      "    - when: never")
        if [ "$matched" = yes ]; then break; fi
        matched=yes
        result="no pipeline"
        ;;
      "      when: never")
        if [ "$matched" = yes ]; then result="no pipeline"; fi
        ;;
      "        on_new_commit: "*)
        if [ "$matched" = yes ]; then result="${line#*on_new_commit: }"; fi
        ;;
    esac
  done < <(workflow_block | awk '$0 == "  rules:" { on = 1; next } /^  [a-z]/ { on = 0 } on')
  if [ -z "$result" ]; then
    result="$(workflow_block | awk '$0 == "  auto_cancel:" { on = 1; next } on { sub(/^ *on_new_commit: /, ""); print; exit }')"
  fi
  echo "$result"
}
assert_eq "a later push cancels the interruptible jobs of a topic merge request's pipeline" \
  interruptible "$(workflow_on_new_commit "${ready[@]}" CI_MERGE_REQUEST_SOURCE_BRANCH_NAME=fix/topic)"
assert_eq "a later merge into develop does not cancel a ready promotion's pipeline" \
  none "$(workflow_on_new_commit "${ready[@]}" "$promotion")"
assert_eq "a later merge into develop does not cancel a draft promotion's pipeline" \
  none "$(workflow_on_new_commit "${draft[@]}" "$promotion")"
for branch in develop-next feature/develop redevelop; do
  assert_eq "a merge request from ${branch} is not a promotion: a later push cancels its pipeline" \
    interruptible "$(workflow_on_new_commit "${ready[@]}" "CI_MERGE_REQUEST_SOURCE_BRANCH_NAME=${branch}")"
done
assert_eq "a later commit does not cancel a train pipeline" none "$(workflow_on_new_commit "${train[@]}")"
assert_eq "a later push does not cancel a push pipeline on main" \
  none "$(workflow_on_new_commit CI_PIPELINE_SOURCE=push CI_COMMIT_BRANCH=main)"
assert_eq "a later push does not cancel a release tag's pipeline" \
  none "$(workflow_on_new_commit CI_PIPELINE_SOURCE=push CI_COMMIT_TAG=v1.2.3)"
assert_eq "a later push does not cancel a scheduled pipeline on develop" \
  none "$(workflow_on_new_commit CI_PIPELINE_SOURCE=schedule CI_COMMIT_BRANCH=develop)"
assert_eq "a push to develop with an open merge request creates no pipeline" "no pipeline" \
  "$(workflow_on_new_commit CI_PIPELINE_SOURCE=push CI_COMMIT_BRANCH=develop CI_OPEN_MERGE_REQUESTS=onetimesecret/onetimesecret!1)"
assert_eq "a push to a topic branch creates no pipeline" "no pipeline" \
  "$(workflow_on_new_commit CI_PIPELINE_SOURCE=push CI_COMMIT_BRANCH=fix/topic)"

protects "a newer merge cancels develop's older push pipeline until that pipeline's browser suites start"
# The ready merge request ran the same jobs before the merge, so develop's
# run is the second one. With `conservative`, GitLab cancels the older
# pipeline only while no job with `interruptible: false` has started in it.
# The auth browser suites are that job on develop. If they were
# interruptible there, a run minutes from its end would be cancelled too,
# and steady merges would leave develop with few finished runs. If another
# job were uninterruptible, runs would stop being cancelled as soon as that
# job started.
assert_eq "a later push cancels a push pipeline on develop that has started no uninterruptible job" \
  conservative "$(workflow_on_new_commit CI_PIPELINE_SOURCE=push CI_COMMIT_BRANCH=develop)"
assert_eq "rule set keep-develop-run, as written" "\
    - !reference [.rules, not-weekly]
    - if: '\$CI_PIPELINE_SOURCE == \"push\" && \$CI_COMMIT_BRANCH == \"develop\"'
      interruptible: false" \
  "$(awk '$0 == "  keep-develop-run:" { on = 1; next } on && /^ {0,2}[^ ]/ { exit } on' "$RULES")"
keeps_run() { rule_matches "$(rule_if keep-develop-run)" "$@"; }
assert_eq "keep-develop-run matches a push to develop" yes \
  "$(keeps_run CI_PIPELINE_SOURCE=push CI_COMMIT_BRANCH=develop)"
assert_eq "keep-develop-run leaves a push to main alone" no \
  "$(keeps_run CI_PIPELINE_SOURCE=push CI_COMMIT_BRANCH=main)"
# A new push to a merge request's branch still cancels its running suites.
assert_eq "keep-develop-run leaves a topic merge request alone" no \
  "$(keeps_run "${ready[@]}" CI_MERGE_REQUEST_SOURCE_BRANCH_NAME=fix/topic)"
assert_eq "every job is interruptible unless it says otherwise" "  interruptible: true" \
  "$(awk '/^[^ #]/ { on = ($0 == "default:"); next } on && /interruptible/' "$ROOT_CONFIG")"
assert_eq "the only other uninterruptible job is a release tag's" "\
.gitlab/ci/release.yml:  interruptible: false
.gitlab/ci/rules.yml:      interruptible: false" \
  "$(cd "$REPO_ROOT" && grep -E '^ *interruptible: false' .gitlab-ci.yml .gitlab/ci/*.yml)"
assert_eq "only the auth suites' template lists keep-develop-run" "\
.gitlab/ci/e2e.yml:    - !reference [.rules, keep-develop-run]" \
  "$(cd "$REPO_ROOT" && grep -E '^ *- !reference \[\.rules, keep-develop-run\]' .gitlab-ci.yml .gitlab/ci/*.yml)"

protects "what rules.yml says about the jobs develop's pipeline does not run again after a merge"
# The comment on full-suite says that the migration jobs, visual and
# acme-pebble run in no push pipeline, that the nightly pipeline runs the
# migration jobs and acme-pebble, and that no scheduled pipeline runs
# visual. For those jobs the run before a merge is the last one for some
# time, and CONTRIBUTING.md says so to whoever merges. A rule added to one
# of the three sets changes that: correct both texts with it.
#
# Whether a rule set can select a job in a pipeline: "yes" when one of its
# own entries has an `if:` that is true there, or no `if:` at all. The path
# lists are not read, so "yes" means the pipeline can have the job, and "no"
# that it never does. An entry with `when: never` would read as "yes" too:
# give CI_PROJECT_PATH so that acme-pebble's fork entry is false.
can_select() { # <rule set> [NAME=value...]
  local name="$1" entry
  shift
  while read -r entry; do
    case "$entry" in
      '!reference [.rules, not-weekly]') ;;
      "if: "*)
        if [ "$(rule_matches "${entry#if: \'}" "$@")" != no ]; then
          echo yes
          return 0
        fi
        ;;
      *)
        echo yes
        return 0
        ;;
    esac
  done < <(gitlab_block .rules "$name")
  echo no
}
project=CI_PROJECT_PATH=onetimesecret/onetimesecret
for name in migrations visual-regression acme-pebble; do
  for branch in develop main; do
    assert_eq "${name} selects no job in a push to ${branch}" no \
      "$(can_select "$name" CI_PIPELINE_SOURCE=push "CI_COMMIT_BRANCH=${branch}" "$project")"
  done
  assert_eq "${name} can select its job in a merge request pipeline" yes \
    "$(can_select "$name" "${ready[@]}" CI_MERGE_REQUEST_TARGET_BRANCH_NAME=develop "$project")"
done
nightly=(CI_PIPELINE_SOURCE=schedule PIPELINE_SCHEDULE=nightly "$project")
assert_eq "the nightly pipeline can run the migration jobs" yes "$(can_select migrations "${nightly[@]}")"
assert_eq "the nightly pipeline can run acme-pebble" yes "$(can_select acme-pebble "${nightly[@]}")"
assert_eq "no scheduled pipeline runs visual" no "$(can_select visual-regression "${nightly[@]}")"
# The jobs a push to develop does run again are selected by these sets.
for name in ruby-lanes ruby-simple auth-lanes auth-suites container-image typescript-checks; do
  assert_eq "${name} can select its jobs in a push to develop" yes \
    "$(can_select "$name" CI_PIPELINE_SOURCE=push CI_COMMIT_BRANCH=develop "$project")"
done
# A promotion's pipeline is a merge request pipeline, so the rule sets select
# in it as in any merge request. The comment on full-suite says what that
# changes: the pipeline can have the migration jobs, visual and acme-pebble.
# The auth lanes and the auth suites are the exception: while a promotion is
# open its pipeline is the only run a merge into develop gets, so auth-lanes
# and auth-suites select in it as in a push to develop. Selected by an auth
# path only, a Ruby change outside those paths would merge into develop with
# no auth job until the push pipeline of the promotion's target. A rule that
# changes one of these changes that comment.
#
# Whether one of a rule set's `if:` entries is true in a pipeline. "no"
# leaves the set's bare path lists as the only way it selects there.
by_condition() { # <rule set> [NAME=value...]
  local name="$1" entry
  shift
  while read -r entry; do
    case "$entry" in
      "if: "*)
        case "$(rule_matches "${entry#if: \'}" "$@")" in
          yes)
            echo yes
            return 0
            ;;
          no) ;;
          *)
            echo "not evaluated"
            return 0
            ;;
        esac
        ;;
    esac
  done < <(gitlab_block .rules "$name")
  echo no
}
promoted=("${ready[@]}" "$promotion" CI_MERGE_REQUEST_TARGET_BRANCH_NAME=main "$project")
for name in migrations visual-regression acme-pebble; do
  assert_eq "${name} can select its job in a promotion's pipeline" yes \
    "$(can_select "$name" "${promoted[@]}")"
done
# The `if:` entries of a rule set that are true in a pipeline, as written.
conditions_true() { # <rule set> [NAME=value...]
  local name="$1" entry
  shift
  while read -r entry; do
    case "$entry" in
      "if: "*)
        if [ "$(rule_matches "${entry#if: \'}" "$@")" = yes ]; then printf '%s\n' "$entry"; fi
        ;;
    esac
  done < <(gitlab_block .rules "$name")
}
pushed=(CI_PIPELINE_SOURCE=push CI_COMMIT_BRANCH=develop "$project")
topic=("${ready[@]}" CI_MERGE_REQUEST_SOURCE_BRANCH_NAME=fix/topic CI_MERGE_REQUEST_TARGET_BRANCH_NAME=develop "$project")
for name in auth-lanes auth-suites; do
  assert_eq "${name} has a condition of its own in a push to develop" yes \
    "$(by_condition "$name" "${pushed[@]}")"
  assert_eq "${name} has a condition of its own in a promotion's pipeline" yes \
    "$(by_condition "$name" "${promoted[@]}")"
  # One entry for both, so a promotion selects by what a push selects by:
  # the entry's `changes:` line, or none, is the same.
  assert_eq "${name}: the entry that selects in a promotion is the one that selects in a push to develop" \
    "$(conditions_true "$name" "${pushed[@]}")" "$(conditions_true "$name" "${promoted[@]}")"
  assert_eq "${name}: one entry selects in a promotion" 1 "$(count "$(conditions_true "$name" "${promoted[@]}")")"
  assert_eq "${name} selects in a topic merge request's pipeline through a path list only" no \
    "$(by_condition "$name" "${topic[@]}")"
  assert_eq "${name}: the ci:auth label selects in a topic merge request's pipeline" yes \
    "$(by_condition "$name" "${topic[@]}" CI_MERGE_REQUEST_LABELS=ci:auth)"
  for branch in develop-next feature/develop redevelop; do
    assert_eq "${name}: a merge request from ${branch} is not a promotion" no \
      "$(by_condition "$name" "${ready[@]}" "CI_MERGE_REQUEST_SOURCE_BRANCH_NAME=${branch}" "$project")"
  done
  own=''
  [ "$name" = auth-suites ] && own=$'\nchanges: !reference [.changes, browser-jobs]'
  assert_eq "${name}'s path lists are the pipeline's, the auth paths and, for the suites, e2e.yml" "\
changes: !reference [.changes, ci]
changes: !reference [.changes, auth]${own}" "$(gitlab_block .rules "$name" | grep '^changes:')"
done

draft_ref='!reference [.rules, not-draft]'
full_ref='!reference [.rules, full-suite]'
# The smoke lane runs in a ready merge request's own pipeline: it is the
# quick check before the train. The environment checks, container-e2e and
# the smoke stage, are manual jobs in a ready merge request's pipeline and
# not offered in a draft's.
draft_jobs="\
baremetal-boot
bash-32-gate
clean-room
compose-smoke
container-e2e
devcontainer
fresh-clone
full-stack-smoke
secret-rotation
smoke-lane"
full_jobs="\
.auth-suite
acme-pebble
container-lite
container-validation
ruby-auth-browser
ruby-auth-lanes
ruby-bundle
ruby-lane-simple
ruby-lanes
ruby-migration-concurrent-boot
ruby-migration-lanes
typescript-pilot
visual"
assert_eq "the jobs that list not-draft" "$draft_jobs" \
  "$(printf '%s\n' "$entries" | awk -F'\t' -v ref="$draft_ref" '$2 == ref { print $1 }' | LC_ALL=C sort -u)"
assert_eq "the jobs that list full-suite" "$full_jobs" \
  "$(printf '%s\n' "$entries" | awk -F'\t' -v ref="$full_ref" '$2 == ref { print $1 }' | LC_ALL=C sort -u)"
while read -r job; do
  assert_eq "${job}: not-draft is its first rule" "$draft_ref" "$(first_entry_of "$job")"
done <<< "$draft_jobs"
while read -r job; do
  assert_eq "${job}: full-suite is its first rule" "$full_ref" "$(first_entry_of "$job")"
done <<< "$full_jobs"
rule_sets_text="$(sed -n '/^\.rules:/,$p' "$RULES" | grep -vE '^  (not-draft|full-suite):')"
assert_not_contains "no rule set includes not-draft" "$draft_ref" "$rule_sets_text"
assert_not_contains "no rule set includes full-suite" "$full_ref" "$rule_sets_text"

protects "each Ruby job uses the rule set of its GitHub job"
for pair in rubocop:ruby-lanes ruby-lanes:ruby-lanes ruby-lane-simple:ruby-simple \
  ruby-auth-lanes:auth-lanes ruby-auth-browser:auth-lanes ruby-billing-lanes:nightly-lanes; do
  assert_contains "${pair%%:*} uses ${pair##*:}" \
    "- !reference [.rules, ${pair##*:}]" "$(gitlab_job "$RUBY_JOBS" "${pair%%:*}")"
done

protects "the frontend build runs in every pipeline that has a lane job that needs it"
# A lane job `needs` frontend-build. When a lane job's rules select it and
# frontend-build's do not, GitLab refuses to create the pipeline.
build_job="$(gitlab_job "$FRONTEND_JOBS" frontend-build)"
for name in ruby-lanes ruby-simple auth-lanes nightly-lanes; do
  assert_contains "frontend-build uses ${name}" "- !reference [.rules, ${name}]" "$build_job"
done
lane_template="$(gitlab_job "$RUBY_JOBS" .lane)"
assert_contains "a lane job waits for frontend-build" "    - job: frontend-build" "$lane_template"
# smoke-lane is also selected by the typescript list, which frontend-build is
# not, so it must not inherit the template's needs.
for job in smoke-lane rubocop; do
  assert_contains "${job} waits on no job" "  needs: []" "$(gitlab_job "$RUBY_JOBS" "$job")"
done
assert_contains "frontend-build waits on no job" "  needs: []" "$build_job"

protects "the gems are installed once: the lanes and browser suites take ruby-bundle's, which is in every pipeline that has one of them"
bundle_job="$(gitlab_job "$RUBY_JOBS" ruby-bundle)"
# Same reason as for frontend-build: a job selected without the job it needs
# makes GitLab refuse the pipeline.
bundle_rules="$(printf '%s\n' "$entries" | awk -F'\t' '$1 == "ruby-bundle" { print $2 }')"
for job in ruby-lanes ruby-lane-simple ruby-auth-lanes ruby-auth-browser ruby-billing-lanes .auth-suite visual; do
  consumer_rules="$(printf '%s\n' "$entries" | awk -F'\t' -v job="$job" '$1 == job { print $2 }')"
  assert_at_least "${job}'s rule sets extracted" 1 "$(count "$consumer_rules")" "rule sets"
  while read -r entry; do
    # A set that only makes a browser suite uninterruptible selects nothing
    # that auth-suites does not.
    [ "$entry" = "!reference [.rules, keep-develop-run]" ] && continue
    assert_contains "ruby-bundle uses ${job}'s ${entry}" "$entry" "$bundle_rules"
  done <<< "$consumer_rules"
done
bundle_need="    - job: ruby-bundle
      artifacts: true"
assert_contains "a lane job takes ruby-bundle's artifact" "$bundle_need" "$lane_template"
assert_contains "ruby-bundle waits on no job" "  needs: []" "$bundle_job"
assert_eq "ruby-bundle runs the bundle step of bin/ci prepare" "    - bin/ci prepare bundle" "$(job_script ruby-bundle)"
# The directory bin/ci prepare installs into, without the packages.
assert_contains "ruby-bundle's artifact is the bundle, without the downloaded packages" "\
    paths:
      - vendor/bundle/" "$(printf '%s\n' "$bundle_job" | grep -vE '^ *#')"
assert_contains "the packages are left out" "      - vendor/bundle/ruby/*/cache/*.gem" "$bundle_job"
expiry_of() { printf '%s\n' "$1" | sed -nE 's/^    expire_in: (.+)$/\1/p'; }
assert_eq "ruby-bundle's artifact is kept as long as frontend-build's" "$(expiry_of "$build_job")" "$(expiry_of "$bundle_job")"
# ruby-bundle's gems are built for the default Ruby.
assert_not_contains "the Ruby preview does not take ruby-bundle's gems" "job: ruby-bundle" \
  "$(gitlab_job "$RUBY_JOBS" ruby-preview-lanes)"

protects "each job runs the lanes, overlays and services of its GitHub job"
rows="$(lane_rows)"
assert_eq "ruby.yml's jobs, lanes, overlays and extra services" "\
smoke-lane smoke - -
ruby-lanes unit - -
ruby-lanes harness - -
ruby-lanes billing - -
ruby-lanes api - -
ruby-lanes full-sqlite - -
ruby-lanes disabled - -
ruby-lanes strategies - -
ruby-lanes full-pg - postgres
ruby-lane-simple simple - -
ruby-auth-lanes full-mfa - -
ruby-auth-lanes full-saml-platform - -
ruby-auth-lanes full-webauthn-verify - -
ruby-auth-lanes full-pg-agnostic - postgres
ruby-auth-browser browser - -
ruby-billing-lanes billing-integration - -
ruby-billing-lanes full-sqlite billing -
ruby-billing-lanes full-pg billing postgres
ruby-billing-lanes full-pg-agnostic billing postgres
valkey-lanes unit - -
valkey-lanes api - -
valkey-lanes simple - -
valkey-lanes disabled - -
valkey-lanes full-sqlite - -
ruby-migration-lanes migrations-sqlite - -
ruby-migration-lanes migrations-pg - postgres
ruby-preview-lanes unit - -
ruby-preview-lanes billing - -
ruby-preview-lanes billing-integration - -
ruby-preview-lanes simple - -
ruby-preview-lanes disabled - -
ruby-preview-lanes full-sqlite - -
ruby-preview-lanes full-mfa - -
ruby-preview-lanes full-saml-platform - -
ruby-preview-lanes full-webauthn-verify - -
ruby-preview-lanes full-sqlite billing -" "$rows"

protects "a lane gets postgres exactly when its env names the test PostgreSQL port"
# compose.test.yml publishes PostgreSQL on 2154, and the lane runner's
# preflight requires every endpoint in a lane's env to answer.
while read -r job lane overlay services; do
  [ -n "$lane" ] || continue
  expected=-
  grep -q '127\.0\.0\.1:2154' "${LANES_DIR}/${lane}/env" 2> /dev/null && expected=postgres
  assert_eq "${job}: ${lane} (overlay ${overlay}) extra services" "$expected" "$services"
done <<< "$rows"
assert_contains "the lane template starts the extra services" \
  "    - bin/ci services up valkey rabbitmq \$LANE_EXTRA_SERVICES" "$lane_template"
assert_contains "the lane template passes the overlay" \
  "    - bin/ci lane \$LANE \$LANE_OVERLAY" "$lane_template"

protects "every lane under tests/lanes/ runs in a GitLab job, or is listed here with where it runs"
# selftest: started by the harness lane's specs, never as a job.
elsewhere=" selftest "
job_lanes=" $(printf '%s\n' "$rows" | awk '{ print $2 }' | tr '\n' ' ')"
for tasks in "$LANES_DIR"/*/tasks; do
  lane="$(basename "$(dirname "$tasks")")"
  case "$elsewhere" in *" ${lane} "*) continue ;; esac
  assert_contains "lane ${lane} is in a job in ruby.yml" " ${lane} " "$job_lanes"
done
for lane in $job_lanes; do
  exists=false
  [ -f "${LANES_DIR}/${lane}/tasks" ] && exists=true
  assert_eq "ruby.yml lane ${lane} is a lane under tests/lanes/" true "$exists"
done

protects "the steps a job adds to the lane template, and the jobs that write the bundle cache"
assert_eq "ruby-lane-simple runs the fresh-schema check, then the lane" "\
    - bash .github/scripts/check-api-v3-fresh-schemas.sh
    - bin/ci lane \$LANE" "$(job_script ruby-lane-simple)"
assert_eq "ruby-auth-browser installs the Playwright browsers, then runs the lane" "\
    - pnpm exec playwright install --with-deps chromium firefox webkit
    - bin/ci lane \$LANE" "$(job_script ruby-auth-browser)"
# Lane jobs only read the cache.
assert_eq "the shared cache is read-only by default" "    policy: pull" \
  "$(gitlab_job "$RUBY_JOBS" .ruby-job | grep '^ *policy:')"
for job in ruby-bundle rubocop smoke-lane; do
  assert_contains "${job} writes the bundle cache" "    policy: pull-push" "$(gitlab_job "$RUBY_JOBS" "$job")"
done

protects "two Ruby jobs with a known intermittent failure retry once after a script failure, and no other test or e2e job retries"
# Since Dec 15 2026 these jobs run once per merge request before it merges:
# in the merge train while trains are on, where one intermittent failure
# drops the merge request from the train, and in the ready merge request's
# own pipeline while they are off, where it blocks the merge. ruby-lanes
# retries for setup failures and a spec that flips (the comment on the job
# lists them; the timing tryout the retry was added for is gone), and
# ruby-auth-browser for "socket hang up" in
# tests/browser/saml_callback_spec.rb. One retry, and only after the script
# failed: a real failure still fails both attempts. The container e2e and
# Playwright suites fix or quarantine a flaky test (e2e/QUARANTINE.md), so
# they never retry.
retry_jobs="$(while read -r file; do
  awk '
    /^[A-Za-z0-9_.][^:]*:$/ { job = $0; sub(/:$/, "", job) }
    /^  retry:/ { print job }' "$file"
done < <(ci_files) | LC_ALL=C sort)"
assert_eq "the jobs that set retry: api-docs-diff for Bump.sh, gitlab-release for the release API, typescript-pilot to 0, and the two Ruby jobs" "\
api-docs-diff
gitlab-release
ruby-auth-browser
ruby-lanes
typescript-pilot" "$retry_jobs"
for job in ruby-lanes ruby-auth-browser; do
  assert_eq "${job} retries once, after a script failure only" "\
  retry:
    max: 1
    when: [script_failure]" "$(gitlab_job "$RUBY_JOBS" "$job" | awk '/^  retry:$/ { on = 1; print; next } on && /^    / { print; next } on { exit }')"
done
assert_eq "typescript-pilot states that it does not retry" "  retry: 0" \
  "$(gitlab_job "$ROOT_CONFIG" typescript-pilot | grep '^  retry:')"
for file in images.yml e2e.yml; do
  assert_eq "no job in ${file} retries" "" "$(grep -n 'retry' "${REPO_ROOT}/.gitlab/ci/${file}" | grep -v '^[0-9]*: *#' || true)"
done

finish
