#!/usr/bin/env bash
#
# tools/ci/tests/wait-http-test.sh
#
# `bin/ci wait-http` against a `curl` stub on PATH that answers from a script
# of responses, one per request.
#
# WHAT THIS PROTECTS
#
# The browser suites start Playwright when this command says the server is
# ready. Saying so too early is the costly direction: a server that answers
# 200 without the bootstrap marker, or 500 while it boots, gives a suite full
# of failures that read as product bugs. Saying no forever is the other: the
# wait must end after its attempts, with the last status in the message, and
# must end at once when the process it waits for is gone. The defaults and
# the status rule are those of the GitHub wait-for-http-service action.
set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TEST_DIR}/../../.." && pwd)"
# assert.sh is linted with tools/testsuite/, in another shellcheck run of the
# strict tier, so this run cannot follow it.
# shellcheck source=tools/testsuite/lib/assert.sh disable=SC1091
source "${REPO_ROOT}/tools/testsuite/lib/assert.sh"

BIN_CI="${REPO_ROOT}/bin/ci"
ACTION="${REPO_ROOT}/.github/actions/wait-for-http-service/action.yml"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
STUBS="${WORK}/stubs"
CALLS="${WORK}/calls.log"
RESPONSES="${WORK}/responses"
mkdir -p "$STUBS"

printf '%s\n' "$ASSERT_SUITE"

# curl: logs its arguments, then takes the next line of the responses file,
# "<status> <body>", and repeats the last line when the file runs out. Status
# 000 is a failed connection: nothing in the body file, exit 7.
cat > "${STUBS}/curl" << 'STUB'
#!/usr/bin/env bash
printf 'curl %s\n' "$*" >> "$STUB_CALLS"
out=/dev/null
while [ "$#" -gt 0 ]; do
  [ "$1" = -o ] && out="$2"
  shift
done
count="$(grep -c '^curl ' "$STUB_CALLS")"
line="$(sed -n "${count}p" "$STUB_RESPONSES")"
[ -n "$line" ] || line="$(tail -n 1 "$STUB_RESPONSES")"
status="${line%% *}"
body="${line#* }"
[ "$body" = "$line" ] && body=""
if [ "$status" = 000 ]; then
  printf '000'
  exit 7
fi
printf '%s\n' "$body" > "$out"
printf '%s' "$status"
STUB
chmod +x "${STUBS}/curl"

# run <response>... -- <wait-http arguments...>: sets OUT, RC and REQUESTS.
run() {
  : > "$RESPONSES"
  while [ "$#" -gt 0 ] && [ "$1" != -- ]; do
    printf '%s\n' "$1" >> "$RESPONSES"
    shift
  done
  shift
  : > "$CALLS"
  OUT="$(env -u GITLAB_CI PATH="${STUBS}:${PATH}" STUB_CALLS="$CALLS" STUB_RESPONSES="$RESPONSES" \
    bash "$BIN_CI" wait-http "$@" 2>&1)"
  RC=$?
  REQUESTS="$(grep -c '^curl ' "$CALLS")"
}

URL=http://127.0.0.1:7143/
FAST=(--interval 0.01)

protects "usage errors exit 64 before any request"
for arguments in "" "localhost:7143" "$URL --attempts" "$URL --attempts 0" "$URL --attempts two" \
  "$URL --interval 0" "$URL --interval 0.0" "$URL --timeout -1" "$URL --status ok" "$URL --pid 0" \
  "$URL --retries 3"; do
  # shellcheck disable=SC2086 # the words of one argument list
  run '200 ok' -- $arguments
  assert_eq "wait-http ${arguments:-(no argument)} exits 64" 64 "$RC"
  assert_eq "wait-http ${arguments:-(no argument)} makes no request" 0 "$REQUESTS"
done

protects "the defaults are the GitHub action's"
default_of() { awk -v key="  $1:" '$0 == key { on = 1; next } on && /^    default:/ { gsub(/[^0-9.]/, ""); print; exit }' "$ACTION"; }
assert_eq "the action's max-attempts default" 30 "$(default_of max-attempts)"
assert_eq "the action's interval-seconds default" 2 "$(default_of interval-seconds)"
assert_eq "the action's timeout-seconds default" 5 "$(default_of timeout-seconds)"
run '200 ok' -- "$URL"
assert_contains "30 requests, 2 seconds apart, when nothing is given" "up to 30 requests, 2s apart" "$OUT"
assert_contains "5 seconds for one request, connecting included" \
  "--connect-timeout 5 --max-time 5 ${URL}" "$(cat "$CALLS")"

protects "ready on the first 2xx, and not before"
run '200 ok' -- "$URL" "${FAST[@]}"
assert_eq "a 200 is ready" 0 "$RC"
assert_eq "one request is enough" 1 "$REQUESTS"
assert_contains "the attempt count and status are reported" "ready after 1 request(s) (HTTP 200)" "$OUT"
run '000' '503 booting' '302 moved' '204' -- "$URL" "${FAST[@]}"
assert_eq "a refused connection, a 503 and a 302 are not ready; the 204 is" 0 "$RC"
assert_eq "it took four requests" 4 "$REQUESTS"
assert_contains "an answer that is not ready is reported with its status" "request 2/30: HTTP 503 (not a 2xx)" "$OUT"

protects "the wait ends after its attempts, with the last status"
run '500 error' -- "$URL" --attempts 3 "${FAST[@]}"
assert_eq "three 500s exit 1" 1 "$RC"
assert_eq "exactly three requests" 3 "$REQUESTS"
assert_contains "the failure names the URL, the count and the last status" \
  "${URL} was not ready after 3 requests (last HTTP status 500: not a 2xx)" "$OUT"
run '000' -- "$URL" --attempts 6 "${FAST[@]}"
assert_eq "a port nothing listens on exits 1" 1 "$RC"
assert_contains "refused connections are reported every fifth request" "request 5/6: HTTP 000" "$OUT"
assert_not_contains "and not in between" "request 4/6" "$OUT"

protects "--status: that status and no other"
run '200 ok' '404 missing' -- "$URL" --status 404 "${FAST[@]}"
assert_eq "the 200 is not ready when 404 is wanted; the 404 is" 0 "$RC"
assert_eq "it took two requests" 2 "$REQUESTS"
run '204' -- "$URL" --status 200 --attempts 2 "${FAST[@]}"
assert_eq "another 2xx is not the status asked for" 1 "$RC"

protects "--contains: a 2xx without the text is not ready"
run '200 <html>loading</html>' '200 <script data-window="__BOOTSTRAP_ME__">' -- \
  "$URL" --contains __BOOTSTRAP_ME__ "${FAST[@]}"
assert_eq "the page with the marker is ready" 0 "$RC"
assert_eq "the page without it was not" 2 "$REQUESTS"
assert_contains "the page without the marker is reported" 'no "__BOOTSTRAP_ME__" in the body' "$OUT"
run '500 __BOOTSTRAP_ME__' -- "$URL" --contains __BOOTSTRAP_ME__ --attempts 2 "${FAST[@]}"
assert_eq "the marker in an error page is not ready" 1 "$RC"
run '200 a.c' '200 abc' -- "$URL" --contains 'a.c' --attempts 1 "${FAST[@]}"
assert_eq "the text is matched as written" 0 "$RC"
run '200 abc' -- "$URL" --contains 'a.c' --attempts 1 "${FAST[@]}"
assert_eq "the text is not a pattern" 1 "$RC"

protects "--pid: a process that is gone ends the wait at the next request"
sleep 60 &
alive=$!
run '000' '200 ok' -- "$URL" --pid "$alive" "${FAST[@]}"
assert_eq "with the process alive the wait goes on to the 200" 0 "$RC"
kill "$alive" 2> /dev/null
wait "$alive" 2> /dev/null
run '000' -- "$URL" --pid "$alive" --attempts 30 "${FAST[@]}"
assert_eq "with the process gone the wait fails" 1 "$RC"
assert_eq "after one request, not thirty" 1 "$REQUESTS"
assert_contains "the failure says the process is gone" "process ${alive} is gone" "$OUT"

finish
