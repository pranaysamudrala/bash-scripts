#!/bin/sh
# install-docker-dnf.sh - kept so old links keep working.
# install-docker.sh now handles every dnf distro; this just hands over to it.
set -eu

main() {
  command -v dnf >/dev/null 2>&1 || {
    echo "[ERROR] No dnf here. Use install-docker.sh, it supports every distro." >&2
    exit 1
  }
  here=$(dirname "$0")
  if [ -f "$here/install-docker.sh" ]; then
    exec sh "$here/install-docker.sh" "$@"
  fi
  tmp=$(mktemp)
  trap 'rm -f "$tmp"' EXIT
  curl -fsSL -o "$tmp" https://raw.githubusercontent.com/pranaysamudrala/bash-scripts/main/install-docker.sh
  sh "$tmp" "$@"
}

main "$@"
