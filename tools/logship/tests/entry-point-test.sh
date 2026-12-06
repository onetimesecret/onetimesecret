#!/usr/bin/env bash
# Test the root entry point without network or log ingestion.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
# shellcheck source=tools/testsuite/lib/assert.sh
source "$ROOT/tools/testsuite/lib/assert.sh"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/repo/bin" "$WORK/stubs"
cp "$ROOT/bin/logship" "$WORK/repo/bin/logship"
cat > "$WORK/stubs/uv" <<'STUB'
#!/usr/bin/env bash
for arg in "$@"; do printf 'arg=[%s]\n' "$arg"; done
exit "${STUB_EXIT:-0}"
STUB
chmod +x "$WORK/stubs/uv"

protects "the root entry point selects the locked package outside the repository"
out="$(cd "$WORK" && PATH="$WORK/stubs:$PATH" bash "$WORK/repo/bin/logship" follow 'two words' --mode caddy)"
assert_contains "locked runtime" $'arg=[run]\narg=[--locked]\narg=[--project]' "$out"
assert_contains "package path" "arg=[$WORK/repo/tools/logship]" "$out"
assert_contains "command selected" $'arg=[logship]\narg=[follow]' "$out"
assert_contains "arguments preserved" $'arg=[two words]\narg=[--mode]\narg=[caddy]' "$out"
PATH="$WORK/stubs:$PATH" STUB_EXIT=7 bash "$WORK/repo/bin/logship" batch service >/dev/null
assert_eq "exit status preserved" 7 "$?"

protects "a missing managed runtime fails without a bare-Python fallback"
PATH=/usr/bin:/bin bash "$WORK/repo/bin/logship" --help >/dev/null 2>&1
assert_eq "missing uv" 69 "$?"

finish
