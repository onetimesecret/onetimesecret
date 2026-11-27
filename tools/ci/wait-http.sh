#!/usr/bin/env bash
#
# tools/ci/wait-http.sh — bin/ci wait-http <url> [<option>...]: request a URL
# until it answers, the logic of the GitHub wait-for-http-service action.
#
#   --attempts <n>         requests before giving up (30)
#   --interval <seconds>   pause between requests; decimals allowed (2)
#   --timeout <seconds>    limit for one request, connecting included (5)
#   --status <code>        the status that counts as ready; without it, any 2xx
#   --contains <text>      ready only when the response body has this text
#   --pid <pid>            give up as soon as this process is gone
#
# The first four are the action's inputs, with its defaults. The last two are
# not in the action:
#
#   --contains  the readiness check of the e2e workflows, which look for
#               __BOOTSTRAP_ME__ in the page: the marker shows that the built
#               assets are served and the bootstrap state is injected, where a
#               bare 2xx shows only that something answers on the port.
#   --pid       a server that died during boot fails the wait at the next
#               request instead of after every attempt.
#
# Exit 0 when the URL is ready, 1 when it is not, 64 for a usage error. It
# changes nothing on the machine, so it runs outside a GitLab job too.
set -uo pipefail

# shellcheck source=tools/ci/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

usage="usage: bin/ci wait-http <url> [--attempts <n>] [--interval <seconds>] [--timeout <seconds>] [--status <code>] [--contains <text>] [--pid <pid>]"
[ "$#" -ge 1 ] || ci_usage_error "$usage"
url="$1"
shift
case "$url" in http://?* | https://?*) ;; *) ci_usage_error "not an http(s) URL: ${url}" ;; esac

attempts=30
interval=2
timeout=5
status=''
contains=''
pid=''
while [ "$#" -gt 0 ]; do
  case "$1" in
    --attempts | --interval | --timeout | --status | --contains | --pid)
      [ "$#" -ge 2 ] || ci_usage_error "$1 needs a value"
      ;;
    *) ci_usage_error "$usage" ;;
  esac
  case "$1" in
    --attempts) attempts="$2" ;;
    --interval) interval="$2" ;;
    --timeout) timeout="$2" ;;
    --status) status="$2" ;;
    --contains) contains="$2" ;;
    --pid) pid="$2" ;;
  esac
  shift 2
done

positive_integer() { [[ "$1" =~ ^[0-9]+$ ]] && [ "$1" -gt 0 ]; }
positive_number() { [[ "$1" =~ ^[0-9]+(\.[0-9]+)?$ ]] && [[ "$1" =~ [1-9] ]]; }
positive_integer "$attempts" || ci_usage_error "--attempts must be a positive integer (got: ${attempts})"
positive_number "$interval" || ci_usage_error "--interval must be a positive number (got: ${interval})"
positive_number "$timeout" || ci_usage_error "--timeout must be a positive number (got: ${timeout})"
[ -z "$status" ] || [[ "$status" =~ ^[1-5][0-9][0-9]$ ]] ||
  ci_usage_error "--status must be an HTTP status code (got: ${status})"
[ -z "$pid" ] || positive_integer "$pid" || ci_usage_error "--pid must be a process id (got: ${pid})"
case "$contains" in *$'\n'*) ci_usage_error "--contains takes one line of text" ;; esac

body="$(mktemp)"
trap 'rm -f "$body"' EXIT

# What one response lacks, or nothing when it is the answer waited for.
missing() { # <status>
  if [ -n "$status" ]; then
    [ "$1" = "$status" ] || {
      printf 'not HTTP %s' "$status"
      return
    }
  elif ! [[ "$1" =~ ^2[0-9][0-9]$ ]]; then
    printf 'not a 2xx'
    return
  fi
  if [ -n "$contains" ] && ! grep -qF -- "$contains" "$body"; then
    printf 'no "%s" in the body' "$contains"
  fi
}

wanted="${status:+HTTP ${status}}"
wanted="${wanted:-a 2xx}${contains:+ with \"${contains}\" in the body}"
printf 'bin/ci wait-http: %s, %s: up to %s requests, %ss apart\n' "$url" "$wanted" "$attempts" "$interval"

attempt=0
code=000
lacks=''
while [ "$attempt" -lt "$attempts" ]; do
  attempt=$((attempt + 1))
  : > "$body"
  code="$(curl -s -o "$body" -w '%{http_code}' --connect-timeout "$timeout" --max-time "$timeout" \
    "$url" 2> /dev/null)" || code=000
  [[ "$code" =~ ^[0-9]{3}$ ]] || code=000
  lacks="$(missing "$code")"
  if [ -z "$lacks" ]; then
    printf 'bin/ci wait-http: %s ready after %s request(s) (HTTP %s)\n' "$url" "$attempt" "$code"
    exit 0
  fi
  # Every fifth request, and every request that got an answer.
  if [ $((attempt % 5)) -eq 0 ] || [ "$code" != 000 ]; then
    printf 'request %s/%s: HTTP %s (%s)\n' "$attempt" "$attempts" "$code" "$lacks"
  fi
  if [ -n "$pid" ] && ! kill -0 "$pid" 2> /dev/null; then
    printf 'bin/ci wait-http: process %s is gone; %s was not ready after %s request(s) (last HTTP status %s)\n' \
      "$pid" "$url" "$attempt" "$code" >&2
    exit 1
  fi
  [ "$attempt" -lt "$attempts" ] && sleep "$interval"
done

printf 'bin/ci wait-http: %s was not ready after %s requests (last HTTP status %s: %s)\n' \
  "$url" "$attempts" "$code" "$lacks" >&2
exit 1
