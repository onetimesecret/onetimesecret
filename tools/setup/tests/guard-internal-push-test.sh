#!/usr/bin/env bash
# Exercise Git's real pre-push protocol without contacting a hosting service.
set -euo pipefail
setup=$(cd "$(dirname "$0")/.." && pwd)
guard="$setup/guard-internal-push.sh"
# shellcheck source=tools/testsuite/lib/assert.sh
source "$setup/../testsuite/lib/assert.sh"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR
internal="$work/onetimesecret/internal/onetimesecret-internal.git"
app="$work/onetimesecret/onetimesecret.git"
git init -q --bare "$internal"
git init -q --bare "$app"
git init -q -b main "$work/clone"
cd "$work/clone"
git config user.email guard@example.org
git config user.name Guard
git remote add records "$internal"
git remote add upstream "$app"
mkdir -p apps docs/security .github/security-review
echo before >apps/server.rb
git add .
git commit -qm initial
base=$(git rev-parse HEAD)
git push -q records HEAD:main HEAD:develop
git push -q upstream HEAD:main

push_check() {
  local label=$1 expect=$2 rc=0 out
  shift 2
  out=$(git push -q "$@" 2>&1) || rc=$?
  if [[ $expect == block ]]; then
    assert_contains "$label" 'Blocked push to onetimesecret-internal' "$out"
    assert_eq "$label rejects the push" 1 "$rc"
  else
    assert_eq "$label ($out)" 0 "$rc"
  fi
}

protects "the hook is shared by worktrees, preserves existing checks and works without pre-commit"
mkdir archive
rc=0
(cd archive && "$guard" --install >/dev/null 2>&1) || rc=$?
assert_eq "nested archive installation refused" 1 "$rc"
assert_eq "outer hooks unchanged" "" "$(find .git/hooks -name pre-push)"
git worktree add -q --detach "$work/linked"
(cd "$work/linked" && "$guard" --install)
"$guard" --install
assert_eq "installed once in common directory" "$guard" "$(cmp -s "$guard" .git/hooks/pre-push && echo "$guard")"
echo review >docs/security/report.md
echo check >.github/security-review/check.sh
echo routing >AGENTS.md
git add .
git commit -qm audit
audit=$(git rev-parse HEAD)
push_check "audit branch via an alias" allow records HEAD:refs/heads/audit
push_check "audit branch via a URL" allow "$internal" HEAD:refs/heads/notes
echo update >>docs/security/report.md
git commit -qam update
push_check "audit update" allow records HEAD:refs/heads/audit
push_check "deletion" allow records :refs/heads/notes

protects "check commits in every ref regardless of the worktree, name or remote alias"
git switch -qc fix "$base"
echo change >>apps/server.rb
git commit -qam fix
fix=$(git rev-parse HEAD)
push_check "application push" allow upstream HEAD:refs/heads/fix
push_check "disguised as a review" block records HEAD:refs/heads/security/review/new
push_check "direct URL" block "$internal" HEAD:refs/heads/fix
push_check "branch update" block records +HEAD:refs/heads/audit
push_check "developer push to develop" block records HEAD:refs/heads/develop
push_check "a second ref contains code" block records "$audit:refs/heads/first" HEAD:refs/heads/second
assert_eq "the first ref was not sent" "" "$(git ls-remote records refs/heads/first)"
git tag -a version -m version
push_check "annotated tag" block records refs/tags/version
git remote add alternate "$app"
git remote set-url --push alternate "$internal"
push_check "the push URL decides" block alternate HEAD:refs/heads/fix
echo before >apps/server.rb
git commit -qam undo
push_check "a reverted fix still publishes its history" block records HEAD:refs/heads/reverted
git switch -q main
git mv apps/server.rb docs/security/renamed.rb
git commit -qm rename
push_check "rename out of the application" block records HEAD:refs/heads/moved

protects "the destination check handles GitLab SSH and HTTPS and GitHub without exposing credentials"
zero=0000000000000000000000000000000000000000
for url in git@gitlab.com:onetimesecret/internal/onetimesecret-internal.git \
  ssh://git@alias:2222/onetimesecret/internal/onetimesecret-internal \
  https://example:placeholder@gitlab.com/onetimesecret/internal/onetimesecret-internal.git/ \
  git@github.com:onetimesecret/onetimesecret-internal.git; do
  rc=0
  out=$("$guard" origin "$url" <<<"HEAD $fix refs/heads/topic $zero" 2>&1) || rc=$?
  assert_eq "internal destination" 1 "$rc"
  assert_not_contains "no URL credentials" placeholder "$out"
done
"$guard" origin git@gitlab.com:other/onetimesecret-internal.git <<<"HEAD $fix refs/heads/topic $zero"
"$guard" origin git@gitlab.com:onetimesecret/onetimesecret.git <<<"HEAD $fix refs/heads/topic $zero"

protects "a sync uses the fetched application tip and the exact merge tree"
git push -q upstream "$fix:refs/heads/develop" "$fix:refs/heads/main"
push_check "published fast-forward" allow records "$fix:refs/heads/develop"
push_check "audit update to internal main" allow records "$audit:refs/heads/main"
git switch -qc sync "$audit"
git merge -q --no-ff -m sync "$fix"
sync=$(git rev-parse HEAD)
echo extra >>apps/server.rb
git commit -qam extra
extra=$(git commit-tree 'HEAD^{tree}' -p "$audit" -p "$fix" -m extra)
push_check "extra edits in a sync" block records "$extra:refs/heads/main"
push_check "verified merge" allow records "$sync:refs/heads/main"
push_check "force rollback of synced application code" block records "+$audit:refs/heads/main"

protects "audit branches may incorporate an existing mirror sync but no private application changes"
git switch -qc review records/audit
git merge -q --no-ff -m catch-up records/main
push_check "an existing audit topic can merge synced main" allow records HEAD:refs/heads/audit
echo extra >>apps/server.rb
git commit -qam extra
push_check "application edits after catch-up" block records HEAD:refs/heads/audit
printf 'before\nchange\n' >apps/server.rb
git commit -qam undo
push_check "a reverted edit after catch-up" block records HEAD:refs/heads/audit

protects "a rebased audit branch is compared as a new one and still publishes no application changes"
git switch -qc topic "$audit"
echo topic >docs/security/topic.md
git add .
git commit -qm topic
old_topic=$(git rev-parse HEAD)
push_check "audit topic before the rebase" allow records HEAD:refs/heads/topic
git rebase -q --onto records/main "$audit"
push_check "a topic rebased on a synced main needs a force" allow records +HEAD:refs/heads/topic
git commit -q --amend -m reworded
push_check "an amended topic" allow records +HEAD:refs/heads/topic
echo hidden >>apps/server.rb
git commit -qam hidden
git commit -q --amend -m rewritten
push_check "an application edit in a rewritten topic" block records +HEAD:refs/heads/topic
printf 'before\nchange\n' >apps/server.rb
git commit -qam undo
push_check "a reverted edit in a rewritten topic" block records +HEAD:refs/heads/topic
push_check "a rewind to an older audit commit" allow records "+$old_topic:refs/heads/topic"

protects "the message for a missing base names a fetch that works in a single-branch clone"
git clone -q --single-branch --branch audit "file://$internal" "$work/single" 2>/dev/null
(
  cd "$work/single"
  git config user.email guard@example.org
  git config user.name Guard
  "$guard" --install >/dev/null
)
single() { git -C "$work/single" "$@"; }
single commit -q --allow-empty -m note
rc=0
out=$(single push -q origin HEAD:refs/heads/single 2>&1) || rc=$?
fetch='git fetch origin main:refs/remotes/origin/main'
assert_eq "blocked without the tracking ref" 1 "$rc"
assert_contains "names the full command" "$fetch" "$out"
single fetch -q origin main
rc=0
single push -q origin HEAD:refs/heads/single 2>/dev/null || rc=$?
assert_eq "the short fetch does not help" 1 "$rc"
single fetch -q origin main:refs/remotes/origin/main
rc=0
out=$(single push -q origin HEAD:refs/heads/single 2>&1) || rc=$?
assert_eq "the named fetch does ($out)" 0 "$rc"

protects "missing internal history and unknown hooks are never silently accepted or replaced"
git remote remove records
push_check "new ref without a known internal base" block "$internal" "$audit:refs/heads/new"
printf '#!/bin/sh\nexit 7\n' >.git/hooks/pre-push
rc=0
"$guard" --install >/dev/null 2>&1 || rc=$?
assert_eq "installation stops on an unrelated hook" 1 "$rc"
assert_contains "unrelated hook preserved" 'exit 7' "$(cat .git/hooks/pre-push)"
printf '#!/bin/sh\n# File generated by pre-commit: fixture\n' >.git/hooks/pre-push
"$guard" --install
assert_contains "managed hook preserved" 'fixture' "$(cat .git/hooks/pre-push)"
cmp "$guard" .git/hooks/pre-push.legacy
finish
