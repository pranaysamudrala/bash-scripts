#!/bin/sh
# install-docker.sh - install Docker Engine, Compose and Buildx on any Linux.
#
#   curl -fsSL https://raw.githubusercontent.com/pranaysamudrala/bash-scripts/main/install-docker.sh | sh
#
# Plain POSIX sh on purpose: Alpine and other small distros ship without bash.
# Everything lives in functions and main() is called on the last line, so a
# download that is cut off half way never runs a partial script.
set -eu

# Debian leaves the sbin folders out of a normal user's PATH, and usermod,
# iptables and modprobe live there.
PATH="$PATH:/usr/local/sbin:/usr/sbin:/sbin"
export PATH

DOCKER_URL="https://download.docker.com/linux"
OS_RELEASE="${OS_RELEASE:-/etc/os-release}"

DRY_RUN=0
FORCE=0
STATIC=0
START=1
TARGET_USER=""

ID="" ID_LIKE="" VERSION_ID="" CODENAME="" UBUNTU_BASE="" DEBIAN_BASE="" PLATFORM="" PRETTY=""
SUDO=""
SERVICE_OK=0

usage() {
  cat <<'USAGE'
Usage: install-docker.sh [options]

Installs Docker Engine, the CLI, Compose and Buildx, starts the service and
adds your user to the docker group. Detects the distro by itself.

Options:
  --dry-run      Print what would run and change nothing
  --force        Run even if Docker is already installed (also upgrades it)
  --static       Skip the package manager, install Docker's static binaries
  --no-start     Do not enable or start the service
  --user NAME    User to add to the docker group (default: the calling user)
  -h, --help     Show this help
USAGE
}

info() { printf '[INFO] %s\n' "$*"; }
warn() { printf '[WARN] %s\n' "$*" >&2; }
die() { printf '[ERROR] %s\n' "$*" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }

# Run a command as root, or only print it with --dry-run.
as_root() {
  if [ "$DRY_RUN" = 1 ]; then
    printf '  + %s\n' "$*"
  else
    $SUDO "$@"
  fi
}

# Write stdin to a root-owned file.
write_file() {
  if [ "$DRY_RUN" = 1 ]; then
    printf '  + write %s\n' "$1"
    sed 's/^/      /'
  else
    $SUDO mkdir -p "$(dirname "$1")"
    $SUDO tee "$1" >/dev/null
    $SUDO chmod 0644 "$1"
  fi
}

# fetch URL [FILE] - TLS is always verified.
fetch() {
  if have curl; then
    curl -fsSL --retry 3 --connect-timeout 15 -o "${2:--}" "$1"
  elif have wget; then
    wget -qO "${2:--}" "$1"
  else
    die "curl or wget is needed to download $1"
  fi
}

# Install a small helper package with whatever package manager is here.
install_package() {
  info "Installing $1"
  if have apt-get; then
    apt_get update && apt_get install -y ca-certificates "$1"
  elif have dnf; then
    as_root dnf install -y "$1"
  elif have yum; then
    as_root yum install -y "$1"
  elif have tdnf; then
    as_root tdnf install -y "$1"
  elif have zypper; then
    as_root zypper --non-interactive install "$1"
  elif have pacman; then
    as_root pacman -Sy --needed --noconfirm "$1"
  elif have apk; then
    as_root apk add --no-cache "$1"
  elif have xbps-install; then
    as_root xbps-install -Sy "$1"
  else
    return 1
  fi
}

# Minimal images have neither curl nor wget.
ensure_downloader() {
  have curl || have wget || install_package curl || die "Install curl or wget first."
}

# ---------------------------------------------------------------- detection --

os_value() {
  # Read one key without letting os-release overwrite our own variables.
  # shellcheck disable=SC1090
  (set +eu; . "$OS_RELEASE" >/dev/null 2>&1; eval "printf '%s' \"\${$1:-}\"")
}

detect_os() {
  [ "$(uname -s)" = Linux ] || die "This script is for Linux. On macOS or Windows use Docker Desktop."
  if [ ! -r "$OS_RELEASE" ]; then
    warn "No $OS_RELEASE found, using static binaries."
    ID=unknown PRETTY="unknown Linux"
    return
  fi
  ID=$(os_value ID)
  ID_LIKE=$(os_value ID_LIKE)
  VERSION_ID=$(os_value VERSION_ID)
  CODENAME=$(os_value VERSION_CODENAME)
  UBUNTU_BASE=$(os_value UBUNTU_CODENAME)
  DEBIAN_BASE=$(os_value DEBIAN_CODENAME)
  PLATFORM=$(os_value PLATFORM_ID)
  PRETTY=$(os_value PRETTY_NAME)
  [ -n "$PRETTY" ] || PRETTY="$ID $VERSION_ID"
}

is_like() {
  case " $ID $ID_LIKE " in *" $1 "*) return 0 ;; esac
  return 1
}

setup_sudo() {
  [ "$(id -u)" = 0 ] && return
  if have sudo; then
    SUDO=sudo
  elif have doas; then
    SUDO=doas
  elif [ "$DRY_RUN" = 0 ]; then
    die "Run this as root, or install sudo or doas first."
  fi
}

# ------------------------------------------------------------ Debian, Ubuntu --

apt_get() {
  # Wait for the lock: fresh cloud servers run unattended-upgrades on boot.
  as_root env DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 "$@"
}

# Which Docker repo and codename fits this Debian-family system?
apt_target() {
  if [ "$ID" = ubuntu ]; then
    REPO=ubuntu SUITE="${UBUNTU_BASE:-$CODENAME}"
  elif [ -n "$UBUNTU_BASE" ]; then
    REPO=ubuntu SUITE="$UBUNTU_BASE" # Mint, Pop!_OS, Zorin, elementary, neon
  elif [ "$ID" = raspbian ]; then
    REPO=raspbian SUITE="$CODENAME"
  elif [ -n "$DEBIAN_BASE" ]; then
    REPO=debian SUITE="$DEBIAN_BASE" # LMDE
  elif is_like ubuntu; then
    REPO=ubuntu SUITE="$CODENAME"
  else
    REPO=debian SUITE="$CODENAME"
  fi

  case "$SUITE" in # Devuan uses its own names for Debian releases
    chimaera) SUITE=bullseye ;;
    daedalus) SUITE=bookworm ;;
    excalibur) SUITE=trixie ;;
  esac

  if [ "$REPO" = debian ] && [ "$ID" != debian ] && [ -z "$DEBIAN_BASE" ] &&
    ! apt_suite_ok "$REPO" "$SUITE"; then
    # MX, antiX, Deepin and friends: fall back to the Debian version number.
    case "$(cat /etc/debian_version 2>/dev/null || true)" in
      11*) SUITE=bullseye ;;
      12*) SUITE=bookworm ;;
      13*) SUITE=trixie ;;
    esac
  fi
}

# True when Docker publishes REPO/SUITE for this CPU architecture.
apt_suite_ok() {
  [ -n "$2" ] || return 1
  fetch "$DOCKER_URL/$1/dists/$2/Release" 2>/dev/null |
    grep '^Architectures:' | grep -qw "$(dpkg --print-architecture 2>/dev/null || echo amd64)"
}

install_apt() {
  apt_get update
  apt_get install -y ca-certificates curl
  apt_target

  if ! apt_suite_ok "$REPO" "$SUITE"; then
    if [ "$REPO" = raspbian ] && apt_suite_ok debian "$SUITE"; then
      REPO=debian # Docker stopped the raspbian repo after bookworm
    else
      newest=trixie
      [ "$REPO" = ubuntu ] && newest=noble
      if apt_suite_ok "$REPO" "$newest"; then
        warn "Docker has no '$REPO/${SUITE:-unknown}' packages yet, using '$REPO/$newest'."
        SUITE=$newest
      else
        warn "Docker has no packages for this CPU, using the distro's own docker.io."
        apt_get install -y docker.io
        apt_get install -y docker-compose-v2 || apt_get install -y docker-compose ||
          install_plugins
        return
      fi
    fi
  fi
  info "Using Docker repo: $REPO/$SUITE"

  # Leftover entries with another Signed-By make every apt update fail.
  for f in /etc/apt/sources.list.d/*; do
    case "$f" in */docker.list | *.disabled) continue ;; esac
    if [ -f "$f" ] && grep -q 'download\.docker\.com' "$f"; then
      as_root mv "$f" "$f.disabled"
    fi
  done

  for p in docker.io docker-compose docker-compose-v2 docker-doc podman-docker containerd runc; do
    if dpkg-query -W -f='${Status}' "$p" 2>/dev/null | grep -q 'ok installed'; then
      info "Removing conflicting package $p"
      apt_get remove -y "$p"
    fi
  done

  as_root install -m 0755 -d /etc/apt/keyrings
  as_root curl -fsSL "$DOCKER_URL/$REPO/gpg" -o /etc/apt/keyrings/docker.asc
  as_root chmod a+r /etc/apt/keyrings/docker.asc
  echo "deb [arch=$(dpkg --print-architecture 2>/dev/null || echo amd64) signed-by=/etc/apt/keyrings/docker.asc] $DOCKER_URL/$REPO $SUITE stable" |
    write_file /etc/apt/sources.list.d/docker.list
  apt_get update
  apt_get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
}

# ------------------------------------------------------ RHEL, Fedora, Amazon --

rpm_repo_file() { # rpm_repo_file DISTRO RELEASE
  write_file /etc/yum.repos.d/docker-ce.repo <<REPO_FILE
[docker-ce-stable]
name=Docker CE Stable
baseurl=$DOCKER_URL/$1/$2/\$basearch/stable
enabled=1
gpgcheck=1
gpgkey=$DOCKER_URL/$1/gpg
REPO_FILE
}

install_rpm() {
  if have dnf; then PM=dnf; elif have yum; then PM=yum; else PM=dnf; fi
  major=${VERSION_ID%%.*}

  if [ "$ID" = amzn ]; then
    # Amazon builds and patches its own Docker; Docker has no Amazon repo.
    if [ "$major" = 2 ] && have amazon-linux-extras; then
      as_root amazon-linux-extras install -y docker
    else
      as_root "$PM" install -y docker
    fi
    install_plugins
    return
  fi

  case "$ID" in
    fedora) distro=fedora ;;
    rhel) distro=rhel ;;
    ol) distro=centos ;; # Oracle Linux only says it is like fedora
    *)
      distro=fedora
      if is_like rhel || is_like centos; then distro=centos; fi
      case "$PLATFORM" in platform:el*) distro=centos ;; esac
      ;;
  esac
  if ! fetch "$DOCKER_URL/$distro/$major/$(uname -m)/stable/repodata/repomd.xml" >/dev/null 2>&1; then
    warn "Docker has no packages for $distro $major on $(uname -m)."
    install_distro_rpm
    return
  fi
  info "Using Docker repo: $distro/$major"
  rpm_repo_file "$distro" "$major"

  if [ -e /run/ostree-booted ]; then # Silverblue, Kinoite, CoreOS, IoT
    as_root rpm-ostree install --idempotent docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
    as_root systemctl enable docker || true
    info "Installed into a new OS image. Reboot to use Docker."
    exit 0
  fi

  for p in docker docker-client docker-common docker-engine docker-latest moby-engine docker-cli podman-docker; do
    if rpm -q "$p" >/dev/null 2>&1; then
      info "Removing conflicting package $p"
      as_root "$PM" remove -y "$p"
    fi
  done

  set -- docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
  # Left to choose, Fedora may pick iptables-legacy, which new kernels lack modules for.
  [ "$distro" != fedora ] || set -- "$@" iptables-nft
  if [ "$PM" = dnf ]; then
    # EL8 and EL9 ship runc, which clashes with the one inside containerd.io.
    as_root dnf install -y --allowerasing "$@"
  else
    as_root yum install -y "$@"
  fi

  # iptables-legacy was already chosen here, but this kernel cannot run it.
  if [ "$distro" = fedora ] && ! as_root iptables -t nat -L -n >/dev/null 2>&1; then
    as_root update-alternatives --set iptables /usr/bin/iptables-nft || true
  fi

  # EL10 moved the netfilter modules Docker needs out of the base kernel.
  if [ "$major" = 10 ] && [ "$distro" != fedora ] && have modprobe &&
    [ -d "/lib/modules/$(uname -r)" ] && ! modprobe -n xt_addrtype 2>/dev/null; then
    as_root dnf install -y "kernel-modules-extra-$(uname -r)" ||
      warn "Could not install kernel-modules-extra. If Docker fails to start: dnf install kernel-modules-extra, then reboot."
  fi
}

# RPM distros that Docker does not build for but that package it themselves.
install_distro_rpm() {
  for p in moby-engine docker docker-engine; do
    as_root "$PM" install -y "$p" || continue
    if [ "$DRY_RUN" = 0 ] && ! have dockerd; then
      # On many RPM distros "docker" is only a wrapper around Podman.
      warn "Package '$p' does not contain Docker Engine, removing it."
      as_root "$PM" remove -y podman-docker || true
      continue
    fi
    for cli in docker-cli moby-cli moby-client; do
      have docker || as_root "$PM" install -y "$cli" || true
    done
    install_plugins
    return
  done
  install_static
}

install_tdnf() { # Photon OS, Azure Linux
  PM=tdnf
  if [ "$ID" = photon ]; then
    as_root tdnf install -y docker docker-cli
  else
    as_root tdnf install -y moby-engine moby-cli
  fi
  as_root tdnf install -y tar gzip || true
  install_plugins
}

# ------------------------------------------------------------- other distros --

install_zypper() {
  if [ -e /usr/sbin/transactional-update ]; then # MicroOS, SLE Micro
    as_root transactional-update --non-interactive pkg install docker docker-compose
    info "Installed into a new snapshot. Reboot, then run: systemctl enable --now docker"
    exit 0
  fi
  if [ "$ID" = sles ] && have SUSEConnect; then
    as_root SUSEConnect -p "sle-module-containers/$VERSION_ID/$(uname -m)" ||
      warn "Could not enable the SLES Containers module, trying anyway."
  fi
  as_root zypper --non-interactive refresh
  as_root zypper --non-interactive install docker
  as_root zypper --non-interactive install docker-compose docker-buildx || install_plugins
}

install_pacman() {
  # Try the local package database first. If it is stale, do a full upgrade:
  # Arch does not support refreshing it without one.
  as_root pacman -S --needed --noconfirm docker docker-compose docker-buildx && return
  # On a system that is months behind, new packages are signed by keys that the
  # old keyring does not know, so the keyring has to come first.
  keyrings=$(pacman -Qq 2>/dev/null | grep -- '-keyring$' || true)
  # shellcheck disable=SC2086
  [ -z "$keyrings" ] || as_root pacman -Sy --noconfirm $keyrings
  as_root pacman -Syu --needed --noconfirm docker docker-compose docker-buildx
}

install_apk() {
  if ! grep -Eq '^[^#].*/community/?$' /etc/apk/repositories 2>/dev/null; then
    main_repo=$(grep -E '^[^#].*/main/?$' /etc/apk/repositories 2>/dev/null | head -n1 || true)
    if [ -n "$main_repo" ]; then
      info "Enabling the Alpine community repository"
      { cat /etc/apk/repositories; echo "${main_repo%/main*}/community"; } >"$TMP/repositories"
      write_file /etc/apk/repositories <"$TMP/repositories"
    fi
  fi
  as_root apk add --update docker docker-cli-compose docker-cli-buildx
}

install_xbps() {
  as_root xbps-install -Syu xbps
  as_root xbps-install -Sy docker docker-compose docker-buildx
}

install_emerge() {
  as_root emerge --noreplace app-containers/docker app-containers/docker-cli app-containers/docker-compose app-containers/docker-buildx
}

install_eopkg() {
  as_root eopkg install -y docker docker-compose
}

# ----------------------------------------------- static binaries and plugins --

# download_verified URL SHA256 FILE
download_verified() {
  [ -n "$2" ] || die "No checksum found for $1"
  if [ "$DRY_RUN" = 1 ]; then
    printf '  + download %s (sha256 %s)\n' "$1" "$2"
    return
  fi
  fetch "$1" "$3"
  printf '%s  %s\n' "$2" "$3" | sha256sum -c - >/dev/null 2>&1 || die "Checksum mismatch for $1"
}

checksum_for() { awk -v f="$2" '{ n = $2; sub(/^\*/, "", n) } n == f { print $1; exit }' "$1"; }

# Compose and Buildx from GitHub, for distros that do not package them.
install_plugins() {
  if [ "$DRY_RUN" = 0 ] && docker compose version >/dev/null 2>&1 && docker buildx version >/dev/null 2>&1; then
    return
  fi
  case "$(uname -m)" in
    x86_64 | amd64) c_arch=x86_64 b_arch=amd64 ;;
    aarch64 | arm64) c_arch=aarch64 b_arch=arm64 ;;
    armv7*) c_arch=armv7 b_arch=arm-v7 ;;
    armv6*) c_arch=armv6 b_arch=arm-v6 ;;
    ppc64le | s390x | riscv64) c_arch=$(uname -m) b_arch=$c_arch ;;
    *)
      warn "No Compose or Buildx build for $(uname -m)."
      return
      ;;
  esac
  dir=/usr/local/lib/docker/cli-plugins
  base=https://github.com/docker

  if [ "$DRY_RUN" = 1 ] || ! docker compose version >/dev/null 2>&1; then
    info "Installing the Compose plugin"
    fetch "$base/compose/releases/latest/download/checksums.txt" "$TMP/compose.sum"
    f="docker-compose-linux-$c_arch"
    download_verified "$base/compose/releases/latest/download/$f" "$(checksum_for "$TMP/compose.sum" "$f")" "$TMP/docker-compose"
    as_root mkdir -p "$dir"
    as_root install -m 0755 "$TMP/docker-compose" "$dir/docker-compose"
  fi
  if [ "$DRY_RUN" = 1 ] || ! docker buildx version >/dev/null 2>&1; then
    info "Installing the Buildx plugin"
    fetch "$base/buildx/releases/latest/download/checksums.txt" "$TMP/buildx.sum"
    f=$(awk -v s=".linux-$b_arch" '{ n = $2; sub(/^\*/, "", n) } substr(n, length(n) - length(s) + 1) == s { print n; exit }' "$TMP/buildx.sum")
    download_verified "$base/buildx/releases/latest/download/$f" "$(checksum_for "$TMP/buildx.sum" "$f")" "$TMP/docker-buildx"
    as_root mkdir -p "$dir"
    as_root install -m 0755 "$TMP/docker-buildx" "$dir/docker-buildx"
  fi
}

install_static() {
  info "Installing Docker's static binaries into /usr/local/bin"
  case "$(uname -m)" in
    x86_64 | amd64) arch=x86_64 ;;
    aarch64 | arm64) arch=aarch64 ;;
    armv7*) arch=armhf ;;
    armv6*) arch=armel ;;
    ppc64le | s390x | riscv64) arch=$(uname -m) ;;
    *) die "Docker has no static build for $(uname -m)." ;;
  esac
  url="$DOCKER_URL/static/stable/$arch"
  version=$(fetch "$url/" | sed -n 's/.*href="docker-\([0-9][0-9.]*\)\.tgz".*/\1/p' |
    sort -t. -k1,1n -k2,2n -k3,3n | tail -n1)
  [ -n "$version" ] || die "Could not find a static build at $url"
  sum=$(fetch "$url/docker-$version.tgz.sha256" | awk '{ print $1; exit }')
  download_verified "$url/docker-$version.tgz" "$sum" "$TMP/docker.tgz"
  if [ "$DRY_RUN" = 0 ]; then tar -xzf "$TMP/docker.tgz" -C "$TMP"; else mkdir -p "$TMP/docker" && : >"$TMP/docker/dockerd"; fi
  for f in "$TMP"/docker/*; do
    as_root install -m 0755 "$f" "/usr/local/bin/$(basename "$f")"
  done
  if ! getent group docker >/dev/null 2>&1; then
    as_root groupadd --system docker 2>/dev/null || as_root addgroup -S docker || true
  fi
  # Docker cannot start without it.
  have iptables || install_package iptables || warn "iptables is missing. Install it before you start Docker."
  if [ -d /run/systemd/system ] || [ -d /etc/systemd/system ]; then
    write_file /etc/systemd/system/docker.service <<'UNIT'
[Unit]
Description=Docker Application Container Engine
Documentation=https://docs.docker.com
After=network-online.target firewalld.service
Wants=network-online.target

[Service]
Type=notify
Environment=PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/dockerd
ExecReload=/bin/kill -s HUP $MAINPID
Restart=always
RestartSec=2
LimitNOFILE=infinity
LimitNPROC=infinity
LimitCORE=infinity
TasksMax=infinity
Delegate=yes
KillMode=process
OOMScoreAdjust=-500

[Install]
WantedBy=multi-user.target
UNIT
  fi
  PATH="$PATH:/usr/local/bin"
  export PATH
  install_plugins
}

# ------------------------------------------------------------- after install --

start_service() {
  if [ "$START" = 0 ]; then
    info "Not starting Docker (--no-start)."
    return
  fi
  if [ -d /run/systemd/system ]; then
    as_root systemctl daemon-reload
    as_root systemctl enable --now docker ||
      die "Docker did not start. See: journalctl -u docker --no-pager | tail -50"
  elif have rc-update && [ -e /etc/init.d/docker ]; then
    as_root rc-update add docker default || true
    as_root rc-service docker start || warn "OpenRC could not start Docker."
  elif [ -d /etc/sv/docker ] && [ -d /var/service ]; then
    [ -e /var/service/docker ] || as_root ln -s /etc/sv/docker /var/service/
  elif [ -e /etc/init.d/docker ] && have service; then
    if have update-rc.d; then as_root update-rc.d docker defaults || true; fi
    as_root service docker start || warn "The init script could not start Docker."
  else
    warn "No init system is running here (container or WSL?). Start Docker yourself with: dockerd &"
    return
  fi
  [ "$DRY_RUN" = 0 ] || return 0

  i=0
  while [ "$i" -lt 30 ]; do
    if $SUDO docker info >/dev/null 2>&1; then
      SERVICE_OK=1
      return
    fi
    i=$((i + 1))
    sleep 1
  done
  warn "Docker is installed but not answering yet. Check the service logs."
}

add_user() {
  user=${TARGET_USER:-${SUDO_USER:-$(id -un)}}
  if [ "$user" = root ]; then return; fi
  id "$user" >/dev/null 2>&1 || die "User '$user' does not exist."
  case " $(id -nG "$user") " in *" docker "*) return ;; esac
  info "Adding $user to the docker group (this gives root-level access)"
  if have usermod; then
    as_root usermod -aG docker "$user"
  else
    as_root addgroup "$user" docker
  fi
  RELOGIN=1
}

finish() {
  echo
  if [ "$DRY_RUN" = 1 ]; then
    info "Dry run only. Nothing was changed."
    return
  fi
  have dockerd || die "Docker Engine was not installed. Try again with --static."
  docker --version
  docker compose version || warn "The Compose plugin is not available."
  echo
  if [ "$SERVICE_OK" = 1 ]; then
    echo "[SUCCESS] Docker is installed and running."
  else
    echo "[SUCCESS] Docker is installed."
  fi
  if [ "${RELOGIN:-0}" = 1 ]; then
    echo "Log out and back in (or run 'newgrp docker') to use docker without sudo."
  fi
  echo "Test it with: docker run --rm hello-world"
}

main() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --dry-run) DRY_RUN=1 ;;
      --force) FORCE=1 ;;
      --static) STATIC=1 ;;
      --no-start) START=0 ;;
      --user)
        [ $# -ge 2 ] || die "--user needs a name"
        TARGET_USER=$2
        shift
        ;;
      -h | --help)
        usage
        exit 0
        ;;
      *) die "Unknown option: $1 (try --help)" ;;
    esac
    shift
  done

  detect_os
  setup_sudo
  info "Detected: $PRETTY ($(uname -m))"

  if [ "$FORCE" = 0 ] && [ "$DRY_RUN" = 0 ] && have dockerd; then
    info "$(docker --version 2>/dev/null || echo 'Docker') is already installed. Use --force to reinstall or upgrade."
    start_service
    add_user
    finish
    return
  fi

  TMP=$(mktemp -d)
  trap 'rm -rf "$TMP"' EXIT

  [ "$ID" = nixos ] || ensure_downloader

  if [ "$STATIC" = 1 ]; then
    install_static
  elif [ "$ID" = nixos ]; then
    die "NixOS is configured by file. Add 'virtualisation.docker.enable = true;' to /etc/nixos/configuration.nix and run nixos-rebuild switch."
  elif is_like debian || is_like ubuntu || [ "$ID" = raspbian ]; then
    install_apt
  elif [ "$ID" = photon ] || [ "$ID" = azurelinux ] || [ "$ID" = mariner ]; then
    install_tdnf
  elif [ "$ID" = amzn ] || is_like fedora || is_like rhel || is_like centos; then
    install_rpm
  elif is_like suse || is_like opensuse || [ "$ID" = sles ]; then
    install_zypper
  elif is_like arch || [ "$ID" = manjaro ]; then
    install_pacman
  elif is_like alpine; then
    install_apk
  elif is_like void; then
    install_xbps
  elif is_like gentoo; then
    install_emerge
  elif [ "$ID" = solus ]; then
    install_eopkg
  # Unknown ID: go by the package manager, then fall back to static binaries.
  elif have apt-get; then
    install_apt
  elif have dnf || have yum; then
    if have dnf; then PM=dnf; else PM=yum; fi
    install_distro_rpm
  elif have pacman; then
    install_pacman
  elif have apk; then
    install_apk
  else
    warn "Unknown distro, using Docker's static binaries."
    install_static
  fi

  start_service
  add_user
  finish
}

main "$@"
