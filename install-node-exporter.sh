#!/usr/bin/env bash
# install-node-exporter.sh - Prometheus Node Exporter as a locked-down service.
#
#   sudo ./install-node-exporter.sh                          # only on localhost
#   sudo ./install-node-exporter.sh --listen 10.0.0.5:9100   # a private address
#   sudo ./install-node-exporter.sh --uninstall
#
# The metrics have no password, so the default is 127.0.0.1. Never listen on a
# public address without a firewall in front.
set -euo pipefail

VERSION=1.13.1
LISTEN=127.0.0.1:9100
UNIT=/etc/systemd/system/node_exporter.service
BIN=/usr/local/bin/node_exporter

info() { printf '[INFO] %s\n' "$*"; }
die() { printf '[ERROR] %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<EOF
Usage: install-node-exporter.sh [options]

  --listen ADDRESS:PORT   Where to serve the metrics (default: $LISTEN)
  --version VERSION       Node Exporter version (default: $VERSION)
  --uninstall             Remove the service, the program and its user
  -h, --help              Show this help
EOF
}

uninstall() {
  systemctl disable --now node_exporter 2>/dev/null || true
  rm -f "$UNIT" "$BIN"
  systemctl daemon-reload
  if id node_exporter >/dev/null 2>&1; then userdel node_exporter; fi
  info "Node Exporter is removed."
}

main() {
  local remove=0 arch name url sum tmp
  while [[ $# -gt 0 ]]; do
    case $1 in
      --listen) [[ ${2:-} =~ ^[]0-9A-Za-z.:[-]*:[0-9]+$ ]] || die "--listen needs ADDRESS:PORT"; LISTEN=$2; shift ;;
      --version) [[ ${2:-} =~ ^v?[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "--version needs a number like 1.13.1"; VERSION=${2#v}; shift ;;
      --uninstall) remove=1 ;;
      -h | --help) usage; exit 0 ;;
      *) die "Unknown option: $1 (try --help)" ;;
    esac
    shift
  done
  [[ $EUID == 0 ]] || die "Run this with sudo."
  [[ -d /run/systemd/system ]] || die "This needs a server that runs systemd."
  if [[ $remove == 1 ]]; then uninstall; exit 0; fi

  case $(uname -m) in
    x86_64) arch=amd64 ;;
    aarch64 | arm64) arch=arm64 ;;
    armv7l) arch=armv7 ;;
    *) die "Unsupported CPU: $(uname -m)" ;;
  esac
  name=node_exporter-$VERSION.linux-$arch
  url=https://github.com/prometheus/node_exporter/releases/download/v$VERSION
  tmp=$(mktemp -d)
  # shellcheck disable=SC2064 # expand now, tmp is local
  trap "rm -rf '$tmp'" EXIT

  info "Downloading Node Exporter $VERSION"
  curl -fsSL --retry 3 -o "$tmp/sums" "$url/sha256sums.txt" || die "Version $VERSION was not found."
  sum=$(awk -v f="$name.tar.gz" '$2 == f { print $1 }' "$tmp/sums")
  [[ -n $sum ]] || die "No checksum for $name.tar.gz"
  curl -fsSL --retry 3 -o "$tmp/$name.tar.gz" "$url/$name.tar.gz"
  echo "$sum  $tmp/$name.tar.gz" | sha256sum -c --status - || die "Checksum mismatch. Not installed."
  tar -xzf "$tmp/$name.tar.gz" -C "$tmp"

  id node_exporter >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin node_exporter
  install -m 0755 "$tmp/$name/node_exporter" "$BIN"
  if command -v restorecon >/dev/null; then restorecon "$BIN" || true; fi

  cat >"$UNIT" <<EOF
[Unit]
Description=Prometheus Node Exporter
Documentation=https://github.com/prometheus/node_exporter
After=network-online.target
Wants=network-online.target

[Service]
User=node_exporter
ExecStart=$BIN --web.listen-address=$LISTEN
Restart=on-failure
RestartSec=5
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=read-only
PrivateTmp=yes
PrivateDevices=yes
ProtectControlGroups=yes
ProtectKernelModules=yes
ProtectKernelTunables=yes
RestrictSUIDSGID=yes
LockPersonality=yes
MemoryDenyWriteExecute=yes
CapabilityBoundingSet=

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable --quiet node_exporter
  systemctl restart node_exporter

  local i host=${LISTEN%:*} port=${LISTEN##*:}
  case $host in '' | 0.0.0.0 | '[::]') host=127.0.0.1 ;; esac
  for ((i = 0; i < 15; i++)); do
    if curl -fs -o /dev/null --noproxy '*' "http://$host:$port/metrics"; then
      info "Running. Metrics: http://$host:$port/metrics"
      case ${LISTEN%:*} in
        '' | 0.0.0.0 | '[::]') info "It listens on every address. Allow port $port only from your Prometheus server." ;;
      esac
      exit 0
    fi
    sleep 1
  done
  die "The service does not answer. See: journalctl -u node_exporter -n 30"
}

main "$@"
