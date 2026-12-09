#!/usr/bin/env bash
#
# tools/acme-pebble/run.sh — bin/acme-pebble: real certificate issuance
# through Caddy's on-demand TLS against Pebble, the ACME test CA, with the
# app's permission endpoint and certificate events in the loop.
#
# Everything runs on loopback, in the foreground of this command:
#
#   valkey              a throwaway datastore (its own redis-server)
#   pebble-challtestsrv DNS for Pebble: every name is 127.0.0.1 unless a
#                       scenario changes it
#   pebble              the CA; it validates http-01 and tls-alpn-01
#                       against Caddy's ports
#   the app             the main config.ru under puma with
#                       ACME_ENDPOINT_ENABLED=true, as on the web hosts:
#                       the endpoint is mounted at /api/internal/acme
#                       (--standalone runs apps/internal/acme/config.ru
#                       instead, which serves the same paths)
#   caddy               an ots-caddy build: on_demand_tls asks the endpoint,
#                       and `events { on cert_failed|cert_obtained
#                       ots_cert_report }` posts the outcome to it
#
# Scenarios. Each one opens a TLS handshake to Caddy for one name and then
# reads what the app recorded for it (fixtures.rb await):
#
#   issued      a ready domain gets a certificate from Pebble, and the app
#               records cert_obtained
#   rejected    Pebble refuses the name (domainBlocklist):
#               cert_failed with urn:ietf:params:acme:error:rejectedIdentifier,
#               shown as reason `rejected`
#   validation  Pebble's DNS points the name at 127.0.0.2, where Caddy does
#               not listen, so the challenge cannot be answered:
#               cert_failed with urn:ietf:params:acme:error:connection,
#               shown as reason `validation`
#   recovered   the same name once DNS points at Caddy again: a
#               certificate, and cert_obtained clears the failure
#   unknown     a name the app does not know: /ask answers 403, Caddy orders
#               nothing, and nothing is recorded
#   unverified  a registered domain whose ownership is not verified: the same
#
# Evidence, under tmp/acme-pebble/ (kept after the run):
#   results.jsonl   one line per scenario: name, ok, the state the app read
#   *.log           each process's output; caddy.log is Caddy's JSON log
#
# Exit status: 0 when every scenario passed, 1 when one failed, 2 when the
# setup failed before any scenario ran.
#
# Needs: bash 4+, curl, openssl, redis-server (or valkey-server), the bundle
# (bundle install), and an ots-caddy binary, which is not public:
#
#   --caddy PATH      an ots-caddy binary (or CADDY_BIN); it must list
#                     events.handlers.ots_cert_report
#   --caddy-src DIR   build one with go from a checkout of
#                     onetime-internal/monorepo's debs/ots-caddy/src (or
#                     OTS_CADDY_SRC)
#
# CI fetches the build pinned in ots-caddy.lock (fetch-ots-caddy.sh).
# Pebble and pebble-challtestsrv are downloaded from Pebble's GitHub
# release named in pebble.lock and checked against its sha256s, unless
# PEBBLE_BIN and CHALLTESTSRV_BIN name binaries to use.
#
# Ports (loopback; override with the variables): ACME_PEBBLE_HTTPS_PORT
# 5001 and ACME_PEBBLE_HTTP_PORT 5002 (Caddy; Pebble validates against
# them), ACME_PEBBLE_CA_PORT 14000 and ACME_PEBBLE_CA_MGMT_PORT 15000
# (Pebble), ACME_PEBBLE_DNS_PORT 8053 and ACME_PEBBLE_DNS_MGMT_PORT 8055
# (pebble-challtestsrv), ACME_PEBBLE_APP_PORT 17043 (the app),
# ACME_PEBBLE_VALKEY_PORT 16390.
#
# Usage: bin/acme-pebble [--caddy PATH | --caddy-src DIR] [--standalone]
#                        [--keep-running]
#
# --keep-running leaves everything up after the scenarios, until Ctrl-C,
# for poking at by hand (curl --resolve, openssl s_client).
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${HERE}/../.." && pwd)"
OUT="${REPO_ROOT}/tmp/acme-pebble"

usage() { awk 'NR > 2 && !/^#/ { exit } NR > 2 { sub(/^# ?/, ""); print }' "${BASH_SOURCE[0]}"; }

CADDY_BIN="${CADDY_BIN:-}"
OTS_CADDY_SRC="${OTS_CADDY_SRC:-}"
KEEP_RUNNING=false
STANDALONE=false
while [ "$#" -gt 0 ]; do
  case "$1" in
    -h | --help) usage; exit 0 ;;
    --caddy) CADDY_BIN="${2:?--caddy needs a path}"; shift 2 ;;
    --caddy-src) OTS_CADDY_SRC="${2:?--caddy-src needs a directory}"; shift 2 ;;
    --keep-running) KEEP_RUNNING=true; shift ;;
    --standalone) STANDALONE=true; shift ;;
    *) printf 'unknown argument: %s (see --help)\n' "$1" >&2; exit 64 ;;
  esac
done

HTTPS_PORT="${ACME_PEBBLE_HTTPS_PORT:-5001}"
HTTP_PORT="${ACME_PEBBLE_HTTP_PORT:-5002}"
CA_PORT="${ACME_PEBBLE_CA_PORT:-14000}"
CA_MGMT_PORT="${ACME_PEBBLE_CA_MGMT_PORT:-15000}"
DNS_PORT="${ACME_PEBBLE_DNS_PORT:-8053}"
DNS_MGMT_PORT="${ACME_PEBBLE_DNS_MGMT_PORT:-8055}"
APP_PORT="${ACME_PEBBLE_APP_PORT:-17043}"
ACME_BASE="http://127.0.0.1:${APP_PORT}/api/internal/acme"
VALKEY_PORT="${ACME_PEBBLE_VALKEY_PORT:-16390}"

# The names the scenarios use. The app refuses reserved TLDs such as .test
# as custom domains, so they sit under example.com; Pebble resolves them
# through pebble-challtestsrv only, never through public DNS.
ZONE='acme-pebble.example.com'
NAME_ISSUED="issued.${ZONE}"
NAME_REJECTED="rejected.${ZONE}"
NAME_VALIDATION="validation.${ZONE}"
NAME_UNKNOWN="unknown.${ZONE}"
NAME_UNVERIFIED="unverified.${ZONE}"

log() { printf '[acme-pebble] %s\n' "$*" >&2; }
die() { log "error: $*"; exit 2; }

# --- Preflight ---------------------------------------------------------------

[ "${BASH_VERSINFO[0]}" -ge 4 ] || die "bash 4 or newer is needed (macOS: brew install bash)"
for tool in curl openssl bundle; do
  command -v "$tool" >/dev/null 2>&1 || die "$tool not found"
done
VALKEY_SERVER="$(command -v valkey-server || command -v redis-server || true)"
[ -n "$VALKEY_SERVER" ] || die "valkey-server or redis-server not found"

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | awk '{print $1}'
  else shasum -a 256 "$1" | awk '{print $1}'; fi
}

platform() {
  local os arch
  os="$(uname -s | tr '[:upper:]' '[:lower:]')"
  case "$(uname -m)" in
    x86_64 | amd64) arch=amd64 ;;
    arm64 | aarch64) arch=arm64 ;;
    *) die "unsupported machine $(uname -m)" ;;
  esac
  case "$os" in linux | darwin) ;; *) die "unsupported OS $os" ;; esac
  printf '%s-%s' "$os" "$arch"
}

lock_value() { # file, key: the value of a KEY=value line
  awk -F= -v key="$2" '$1 == key { print $2; exit }' "$1"
}

# Download one Pebble release binary into tmp/acme-pebble/bin/<version>/
# and print its path. The archive must match pebble.lock.
fetch_pebble_tool() {
  local name="$1" plat version want var url dir archive got
  plat="$(platform)"
  version="$(lock_value "${HERE}/pebble.lock" PEBBLE_VERSION)"
  var="PEBBLE_SHA256_${name//-/_}_${plat//-/_}"
  want="$(lock_value "${HERE}/pebble.lock" "$var")"
  [ -n "$want" ] || die "pebble.lock has no ${var}"
  dir="${REPO_ROOT}/tmp/acme-pebble-bin/${version}"
  if [ ! -x "${dir}/${name}" ]; then
    mkdir -p "$dir"
    archive="${dir}/${name}-${plat}.tar.gz"
    url="https://github.com/letsencrypt/pebble/releases/download/${version}/${name}-${plat}.tar.gz"
    log "downloading ${name} ${version} (${plat})"
    curl -fsSL -o "$archive" "$url" || die "could not download ${url}"
    got="$(sha256_of "$archive")"
    [ "$got" = "$want" ] || { rm -f "$archive"; die "${archive}: sha256 ${got}, pebble.lock says ${want}"; }
    tar -xzf "$archive" -C "$dir" --strip-components=3 "${name}-${plat}/${plat%-*}/${plat#*-}/${name}"
    rm -f "$archive"
    chmod +x "${dir}/${name}"
  fi
  printf '%s' "${dir}/${name}"
}

PEBBLE_BIN="${PEBBLE_BIN:-}"
CHALLTESTSRV_BIN="${CHALLTESTSRV_BIN:-}"
[ -n "$PEBBLE_BIN" ] || PEBBLE_BIN="$(fetch_pebble_tool pebble)"
[ -n "$CHALLTESTSRV_BIN" ] || CHALLTESTSRV_BIN="$(fetch_pebble_tool pebble-challtestsrv)"

if [ -z "$CADDY_BIN" ] && [ -n "$OTS_CADDY_SRC" ]; then
  command -v go >/dev/null 2>&1 || die "--caddy-src needs go"
  [ -f "${OTS_CADDY_SRC}/main.go" ] || die "${OTS_CADDY_SRC} is not debs/ots-caddy/src (no main.go)"
  mkdir -p "${REPO_ROOT}/tmp/acme-pebble-bin"
  CADDY_BIN="${REPO_ROOT}/tmp/acme-pebble-bin/caddy"
  log "building ots-caddy from ${OTS_CADDY_SRC}"
  (cd "$OTS_CADDY_SRC" && go build -trimpath -o "$CADDY_BIN" .) || die "go build failed"
fi
[ -n "$CADDY_BIN" ] || die "no Caddy: pass --caddy PATH or --caddy-src DIR (see --help)"
[ -x "$CADDY_BIN" ] || die "${CADDY_BIN} is not executable"
"$CADDY_BIN" list-modules 2>/dev/null | grep -qx 'events.handlers.ots_cert_report' ||
  die "${CADDY_BIN} has no events.handlers.ots_cert_report module: use an ots-caddy build"

# The app's config files, as tools/ci/prepare.sh seeds them: only the ones
# that are missing, so a developer's own etc/*.yaml stay as they are. The
# settings this run depends on come from the environment below.
for file in "${REPO_ROOT}"/etc/defaults/*.defaults.*; do
  [ -f "$file" ] || continue
  target="${REPO_ROOT}/etc/$(basename "$file" | sed 's/\.defaults//')"
  [ -f "$target" ] || cp "$file" "$target"
done

# --- Processes ---------------------------------------------------------------

# Everything below talks to loopback only. A proxy from the environment
# would catch Caddy's permission request (its http client honours
# HTTP_PROXY) and the checks' curl calls.
unset http_proxy https_proxy HTTP_PROXY HTTPS_PROXY all_proxy ALL_PROXY

rm -rf "$OUT"
mkdir -p "$OUT"
: >"${OUT}/results.jsonl"

PIDS=()
cleanup() {
  local pid
  for pid in "${PIDS[@]:-}"; do
    [ -n "$pid" ] && kill "$pid" 2>/dev/null || true
  done
  wait 2>/dev/null || true
}
trap cleanup EXIT
trap 'exit 130' INT TERM

start() { # name, then the command; output goes to $OUT/<name>.log
  local name="$1"
  shift
  "$@" >"${OUT}/${name}.log" 2>&1 &
  PIDS+=("$!")
}

wait_for() { # description, seconds, then a command that succeeds when ready
  local what="$1" seconds="$2" i
  shift 2
  for ((i = 0; i < seconds * 4; i++)); do
    "$@" >/dev/null 2>&1 && return 0
    sleep 0.25
  done
  die "${what} did not come up within ${seconds}s (logs in ${OUT})"
}

# The app's environment: production mode, its own datastore, the
# caddy_on_demand strategy. Secrets are throwaway values, as in
# tests/lanes/base.env.
export RACK_ENV=production
export REDIS_URL="redis://127.0.0.1:${VALKEY_PORT}/0"
export VALKEY_URL="$REDIS_URL"
export SECRET=decafbaddecafbaddecafbaddecafbaddecafbaddecafbaddecafbaddecafbad
export SESSION_SECRET=deadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeef
export AUTH_SECRET=cafef00dcafef00dcafef00dcafef00dcafef00dcafef00dcafef00dcafef00d
export ARGON2_SECRET=feedfacefeedfacefeedfacefeedfacefeedfacefeedfacefeedfacefeedface
export ACCOUNT_ID_SECRET=0ff1ce0ff1ce0ff1ce0ff1ce0ff1ce0ff1ce0ff1ce0ff1ce0ff1ce0ff1ce0ff
export FEDERATION_SECRET=baddcafebaddcafebaddcafebaddcafebaddcafebaddcafebaddcafebaddcafe
export IDENTIFIER_SECRET=d00dfeedd00dfeedd00dfeedd00dfeedd00dfeedd00dfeedd00dfeedd00dfeed
export AUTHENTICATION_MODE=simple
export ENABLE_ORGS=true
export DOMAINS_ENABLED=true
export DOMAINS_VALIDATION_STRATEGY=caddy_on_demand
# The install's own site name, apart from the zone: custom domains may not
# overlap it.
export HOST=onetime.acme-pebble.example.org
export DEFAULT_DOMAIN="$HOST"
export SSL=false
export TZ=UTC
export ONETIME_HOME="$REPO_ROOT"

# A CA and a certificate for Pebble's own HTTPS listener. Caddy trusts the
# CA for the ACME directory (acme_ca_root). Pebble signs the certificates it
# issues with a separate root it generates at start.
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 2 \
  -subj '/CN=acme-pebble test CA' -keyout "${OUT}/ca.key" -out "${OUT}/ca.pem" \
  -addext 'basicConstraints=critical,CA:TRUE' -addext 'keyUsage=critical,keyCertSign' \
  >/dev/null 2>&1 || die "openssl could not make the test CA"
openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj '/CN=localhost' \
  -keyout "${OUT}/pebble.key" -out "${OUT}/pebble.csr" >/dev/null 2>&1
printf 'subjectAltName=DNS:localhost,IP:127.0.0.1\nextendedKeyUsage=serverAuth\n' >"${OUT}/pebble.ext"
openssl x509 -req -in "${OUT}/pebble.csr" -CA "${OUT}/ca.pem" -CAkey "${OUT}/ca.key" \
  -CAcreateserial -days 2 -extfile "${OUT}/pebble.ext" -out "${OUT}/pebble.pem" >/dev/null 2>&1 ||
  die "openssl could not sign Pebble's certificate"

sed -e "s|@CA_PORT@|${CA_PORT}|g" -e "s|@CA_MGMT_PORT@|${CA_MGMT_PORT}|g" \
  -e "s|@HTTP_PORT@|${HTTP_PORT}|g" -e "s|@HTTPS_PORT@|${HTTPS_PORT}|g" \
  -e "s|@CERT@|${OUT}/pebble.pem|g" -e "s|@KEY@|${OUT}/pebble.key|g" \
  -e "s|@REJECTED@|${NAME_REJECTED}|g" \
  "${HERE}/pebble.json.in" >"${OUT}/pebble.json"

sed -e "s|@CA_PORT@|${CA_PORT}|g" -e "s|@CA_ROOT@|${OUT}/ca.pem|g" \
  -e "s|@HTTP_PORT@|${HTTP_PORT}|g" -e "s|@HTTPS_PORT@|${HTTPS_PORT}|g" \
  -e "s|@ACME_BASE@|${ACME_BASE}|g" -e "s|@STORAGE@|${OUT}/caddy-data|g" \
  -e "s|@LOG@|${OUT}/caddy.log|g" \
  "${HERE}/Caddyfile.in" >"${OUT}/Caddyfile"

log "starting valkey on 127.0.0.1:${VALKEY_PORT}"
start valkey "$VALKEY_SERVER" --bind 127.0.0.1 --port "$VALKEY_PORT" --save '' --appendonly no
wait_for valkey 10 bash -c "exec 3<>/dev/tcp/127.0.0.1/${VALKEY_PORT}"

log "starting pebble-challtestsrv (DNS 127.0.0.1:${DNS_PORT})"
start challtestsrv "$CHALLTESTSRV_BIN" -defaultIPv4 127.0.0.1 -defaultIPv6 '' \
  -dnsserver "127.0.0.1:${DNS_PORT}" -management "127.0.0.1:${DNS_MGMT_PORT}" \
  -http01 '' -https01 '' -tlsalpn01 '' -doh ''
wait_for pebble-challtestsrv 10 bash -c "exec 3<>/dev/tcp/127.0.0.1/${DNS_MGMT_PORT}"

log "starting pebble (https://127.0.0.1:${CA_PORT}/dir)"
# NOSLEEP: no random pause before validation. NONCEREJECT=0: no injected
# badNonce errors, which acmez retries anyway and which would only slow
# the run.
PEBBLE_VA_NOSLEEP=1 PEBBLE_WFE_NONCEREJECT=0 \
  start pebble "$PEBBLE_BIN" -config "${OUT}/pebble.json" -dnsserver "127.0.0.1:${DNS_PORT}"
wait_for pebble 15 curl -fsS --cacert "${OUT}/ca.pem" -o /dev/null "https://127.0.0.1:${CA_PORT}/dir"

if [ "$STANDALONE" = true ]; then
  RACKUP="${REPO_ROOT}/apps/internal/acme/config.ru"
else
  RACKUP="${REPO_ROOT}/config.ru"
  export ACME_ENDPOINT_ENABLED=true
fi
log "starting the app (${RACKUP#"${REPO_ROOT}"/}, ${ACME_BASE})"
start app bundle exec --gemfile "${REPO_ROOT}/Gemfile" puma --dir "$REPO_ROOT" \
  -b "tcp://127.0.0.1:${APP_PORT}" -t 1:4 "$RACKUP"
# 403 from /ask: the endpoint is up and refuses an unknown name.
wait_for 'the ACME endpoint' 120 bash -c \
  "[ \"\$(curl -s -o /dev/null -w '%{http_code}' '${ACME_BASE}/ask?domain=probe.${ZONE}')\" = 403 ]"

log 'registering the domains'
(cd "$REPO_ROOT" && bundle exec ruby "${HERE}/fixtures.rb" ready "$NAME_ISSUED" "$NAME_REJECTED" "$NAME_VALIDATION") \
  >>"${OUT}/fixtures.log" 2>&1 || die "fixtures.rb ready failed (${OUT}/fixtures.log)"
(cd "$REPO_ROOT" && bundle exec ruby "${HERE}/fixtures.rb" unverified "$NAME_UNVERIFIED") \
  >>"${OUT}/fixtures.log" 2>&1 || die "fixtures.rb unverified failed (${OUT}/fixtures.log)"

log "starting caddy ($("$CADDY_BIN" version | awk '{print $1}'))"
start caddy "$CADDY_BIN" run --config "${OUT}/Caddyfile" --adapter caddyfile
wait_for caddy 15 bash -c "exec 3<>/dev/tcp/127.0.0.1/${HTTPS_PORT}"

# --- Scenarios -----------------------------------------------------------------

dns() { # path, JSON body: pebble-challtestsrv's management API
  curl -fsS -o /dev/null -X POST -d "$2" "http://127.0.0.1:${DNS_MGMT_PORT}/$1"
}

# Open a handshake to Caddy for $1 and print the issuer of the certificate
# it served, or nothing when there was none within $2 seconds. Caddy
# obtains an on-demand certificate during the handshake, so this waits for
# the order. A failed order keeps the handshake open: Caddy retries it
# after 60s and 120s before giving up at 180s, and the cert_failed event
# of the first attempt is all the scenario needs, so those are cut short.
# A later handshake for a name whose order is still retrying waits for the
# next retry (recovered).
handshake_issuer() {
  local pem="${OUT}/handshake.pem" pid i
  : >"$pem"
  openssl s_client -connect "127.0.0.1:${HTTPS_PORT}" -servername "$1" </dev/null 2>/dev/null |
    sed -n '/-----BEGIN CERTIFICATE-----/,/-----END CERTIFICATE-----/p' >"$pem" &
  pid=$!
  for ((i = 0; i < $2 * 4; i++)); do
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.25
  done
  pkill -f -- "-servername $1" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  [ -s "$pem" ] || return 0
  openssl x509 -noout -issuer -in "$pem" 2>/dev/null | sed 's/^issuer= *//'
}

FAILED=0
record() { # scenario, ok (true|false), what was seen, app state JSON
  local state="${4:-null}"
  [ -n "$state" ] || state=null
  printf '{"scenario":"%s","ok":%s,"seen":"%s","state":%s}\n' "$1" "$2" "${3//\"/\\\"}" "$state" >>"${OUT}/results.jsonl"
  if [ "$2" = true ]; then log "PASS ${1}: ${3}"; else log "FAIL ${1}: ${3} state=${state}"; FAILED=1; fi
}

await() { # name, expectation, [reason]: prints the state, fails on no match
  (cd "$REPO_ROOT" && bundle exec ruby "${HERE}/fixtures.rb" await "$@" 2>>"${OUT}/fixtures.log")
}

# A handshake that should be served a Pebble certificate, then the app
# state that should follow.
expect_certificate() { # scenario, name
  local issuer state
  issuer="$(handshake_issuer "$2" 90)"
  if [[ "$issuer" != *Pebble* ]]; then
    record "$1" false "no Pebble certificate for $2 (issuer: ${issuer:-none})" "$(await "$2" obtained || true)"
    return
  fi
  if state="$(await "$2" obtained)"; then
    record "$1" true "certificate from ${issuer}; app recorded cert_obtained" "$state"
  else
    record "$1" false "certificate from ${issuer}, but the app did not record cert_obtained" "$state"
  fi
}

expect_failure() { # scenario, name, reason
  local issuer state
  issuer="$(handshake_issuer "$2" 10)"
  if [ -n "$issuer" ]; then
    record "$1" false "$2 was served a certificate from ${issuer}" "$(await "$2" failed "$3" || true)"
    return
  fi
  if state="$(await "$2" failed "$3")"; then
    record "$1" true "handshake refused; app shows reason $3" "$state"
  else
    record "$1" false "handshake refused, but the app does not show reason $3" "$state"
  fi
}

expect_refused() { # scenario, name: /ask refuses, so nothing is ordered
  local issuer state
  issuer="$(handshake_issuer "$2" 10)"
  if [ -n "$issuer" ]; then
    record "$1" false "$2 was served a certificate from ${issuer}" ""
    return
  fi
  if state="$(await "$2" untouched)"; then
    record "$1" true "handshake refused; nothing recorded" "$state"
  else
    record "$1" false "handshake refused, but the app recorded an event" "$state"
  fi
}

expect_certificate issued "$NAME_ISSUED"
expect_failure rejected "$NAME_REJECTED" rejected

# Not SERVFAIL: Pebble reports a failed lookup as `malformed`, which Let's
# Encrypt does not (it says `dns`), so the app would rightly show `other`.
dns add-a "{\"host\":\"${NAME_VALIDATION}\",\"addresses\":[\"127.0.0.2\"]}"
expect_failure validation "$NAME_VALIDATION" validation
dns clear-a "{\"host\":\"${NAME_VALIDATION}\"}"
expect_certificate recovered "$NAME_VALIDATION"

expect_refused unknown "$NAME_UNKNOWN"
expect_refused unverified "$NAME_UNVERIFIED"

# The permission endpoint's own log line for each name, as evidence that
# Caddy asked before ordering.
grep -h 'Domain check:' "${OUT}/app.log" >"${OUT}/ask.log" 2>/dev/null || true

if [ "$FAILED" -eq 0 ]; then log "all scenarios passed (${OUT}/results.jsonl)"
else log "some scenarios failed (${OUT}/results.jsonl, logs in ${OUT})"; fi

if [ "$KEEP_RUNNING" = true ]; then
  log "still running; Ctrl-C to stop. Try:"
  log "  curl -sk --resolve ${NAME_ISSUED}:${HTTPS_PORT}:127.0.0.1 https://${NAME_ISSUED}:${HTTPS_PORT}/"
  wait
fi

exit "$FAILED"
