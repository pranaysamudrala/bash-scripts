#!/usr/bin/env bash
# distro-test.sh - prove install-docker.sh works on a distro.
#
# Installs Docker inside a container of the given image, starts the daemon it
# installed and runs hello-world with it. Needs Docker on the host.
#
#   tests/distro-test.sh debian:13 rockylinux/rockylinux:9 alpine:3.22
#   INSTALL_ARGS=--static tests/distro-test.sh debian:13
#
# EXTRA_CA=/path/to/bundle.crt makes each container trust a corporate proxy.
# Use a full bundle: it replaces the default one for programs written in Go.
set -uo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
logs=${LOG_DIR:-$(mktemp -d)}
# Test a copy, so editing the script during a long run cannot break it.
copy=$(mktemp -d)
trap 'rm -rf "$copy"' EXIT
cp "$root"/*.sh "$copy/"
failed=0

read -r -d '' inner <<'INNER' || true
set -e
if [ -s /extra-ca.crt ]; then
  # Alpine, Arch and others fetch packages over HTTPS, so trust the CA first.
  for b in /etc/ssl/certs/ca-certificates.crt /etc/ssl/cert.pem /etc/pki/tls/certs/ca-bundle.crt /var/lib/ca-certificates/ca-bundle.pem /etc/ssl/ca-bundle.pem; do
    [ ! -s "$b" ] || cat /extra-ca.crt >>"$b" 2>/dev/null || true
  done
  if command -v apt-get >/dev/null; then
    { apt-get update && apt-get install -y ca-certificates; } >/dev/null 2>&1 || true
  fi
  for d in /usr/local/share/ca-certificates /etc/pki/ca-trust/source/anchors /etc/pki/trust/anchors /etc/ca-certificates/trust-source/anchors; do
    [ ! -d "$d" ] || cp /extra-ca.crt "$d/extra-ca.crt"
  done
  { update-ca-certificates || update-ca-trust; } >/dev/null 2>&1 || true
fi
sh /repo/install-docker.sh $INSTALL_ARGS
PATH="$PATH:/usr/local/bin"
docker compose version
docker buildx version
# An older host kernel would hide this: newer ones have no legacy iptables.
if grep -q '^ID=fedora' /etc/os-release; then iptables -V | grep nf_tables; fi
# Behind a proxy the containers share the host's network, so take turns.
if [ -d /lock ]; then exec 9>/lock/daemon && flock 9; fi
dockerd >/tmp/dockerd.log 2>&1 &
i=0
until docker info >/dev/null 2>&1; do
  i=$((i + 1))
  [ "$i" -lt 40 ] || { tail -20 /tmp/dockerd.log; exit 1; }
  sleep 1
done
docker run --rm hello-world | grep 'Hello from Docker'
kill "$(cat /var/run/docker.pid)"
while [ -e /var/run/docker.pid ]; do sleep 1; done
if [ -d /lock ]; then flock -u 9; fi
sh /repo/install-docker.sh --force >/tmp/second.log 2>&1 || { echo "second run failed"; tail -20 /tmp/second.log; exit 1; }
INNER

for image in "$@"; do
  log="$logs/${image//[\/:]/_}.log"
  args=(--rm --privileged -v "$copy:/repo:ro" -v /var/lib/docker -e "INSTALL_ARGS=${INSTALL_ARGS:-}")
  if [ -n "${EXTRA_CA:-}" ]; then args+=(-v "$EXTRA_CA:/extra-ca.crt:ro" -e SSL_CA_CERT_FILE=/extra-ca.crt -e SSL_CERT_FILE=/extra-ca.crt); fi
  if [ -n "${HTTPS_PROXY:-}" ]; then args+=(--network host -v /tmp/distro-test-lock:/lock -e HTTPS_PROXY -e NO_PROXY -e https_proxy -e no_proxy); fi
  if timeout "${TEST_TIMEOUT:-900}" docker run "${args[@]}" "$image" sh -c "$inner" >"$log" 2>&1; then
    printf 'PASS  %-45s %s\n' "$image" "$(grep -m1 -oE 'Docker version [0-9.]+' "$log")"
  else
    printf 'FAIL  %-45s see %s\n' "$image" "$log"
    failed=1
  fi
done
exit "$failed"
