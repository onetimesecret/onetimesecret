#!/usr/bin/env bash
# Run against a built lite image. No host ports, network or live datastore.
set -euo pipefail
image=${1:?usage: lite-startup.sh IMAGE}
work=$(mktemp -d)
trap 'rm -f "$work/config.yaml"; rmdir "$work"' EXIT
printf 'redis:\n  uri: redis://store:6379/0\n' >"$work/config.yaml"
run=(docker run --rm --network none --entrypoint bash)
mounted=(-v "$work/config.yaml:/app/etc/config.yaml:ro")
failed=0

for start in 1 2; do
  if ! "${run[@]}" -i "${mounted[@]}" -e SECRET=stable-test-key "$image" -es >/dev/null <<'START'; then
    cd /
    mkdir -p /run/s6/container_environment
    bash /etc/s6-overlay/scripts/init
    cd /run/s6/container_environment
    test "$(cat LITE_DATASTORE)" = external
    test ! -e SECRET
    test ! -e AUTH_ENABLED
START
    echo "Mounted redis.uri must select external mode on start $start" >&2
    failed=1
  fi
done

if output=$("${run[@]}" "${mounted[@]}" "$image" -ec '
  mkdir -p /run/s6/container_environment
  bash /etc/s6-overlay/scripts/init
' 2>&1) || [[ $output != *'Set SECRET or site.secret'* ]]; then
  echo 'External mode must reject the placeholder SECRET' >&2
  failed=1
fi

printf 'redis:\n  uri: [invalid-marker\n' >"$work/config.yaml"
if output=$("${run[@]}" "${mounted[@]}" -e ONETIME_DEBUG=true "$image" -ec '
  mkdir -p /run/s6/container_environment
  bash /etc/s6-overlay/scripts/init
' 2>&1) || [[ $output != *'Cannot resolve redis.uri'* || $output == *invalid-marker* ]]; then
  echo 'Invalid configuration must stop startup without echoing YAML' >&2
  failed=1
fi

"${run[@]}" -i "$image" -es >/dev/null <<'START'
  mkdir -p /run/s6/container_environment
  bash /etc/s6-overlay/scripts/init
  cd /run/s6/container_environment
  test "$(cat LITE_DATASTORE)" = bundled
  test -s SECRET
  test "$(cat AUTH_ENABLED)" = false
START

for debug in true 1; do
  output=$("${run[@]}" -e ONETIME_DEBUG="$debug" \
    -e REDIS_URL=redis://user:redis-marker@localhost:6379/0 \
    -e VALKEY_URL=valkey://user:valkey-marker@localhost:6379/0 \
    "$image" /app/bin/entrypoint.sh true 2>&1)
  if [[ $output != *'REDIS_URL=<set>'* || $output != *'VALKEY_URL=<set>'* ||
    $output == *redis-marker* || $output == *valkey-marker* ]]; then
    echo "ONETIME_DEBUG=$debug must provide diagnostics without credentials" >&2
    failed=1
  fi
done
exit "$failed"
