#!/usr/bin/env bash
# server-audit.sh - read-only security check of a Linux server.
#
#   sudo ./server-audit.sh           # report on screen
#   sudo ./server-audit.sh --json    # one JSON object per line, for tools
#
# Changes nothing. Exit code: 0 no failures, 1 at least one FAIL, 2 bad usage.
# No pipefail: "x | grep -q y" would then fail at random when grep stops early,
# and an audit must not report a missing firewall that is there.
set -u

JSON=0 QUIET=0
PASS=0 WARN=0 FAIL=0 SKIP=0
BOLD='' RED='' RESET=''

usage() {
  cat <<'EOF'
Usage: server-audit.sh [--json] [--quiet]

  --json     Print one JSON object per check
  --quiet    Hide checks that passed or were skipped
  -h, --help Show this help
EOF
}

# result STATUS AREA MESSAGE [HOW TO FIX]
result() {
  local status=$1 area=$2 message=$3 fix=${4:-}
  case $status in
    PASS) PASS=$((PASS + 1)) ;;
    WARN) WARN=$((WARN + 1)) ;;
    FAIL) FAIL=$((FAIL + 1)) ;;
    SKIP) SKIP=$((SKIP + 1)) ;;
  esac
  if [[ $QUIET == 1 && ($status == PASS || $status == SKIP) ]]; then return; fi
  if [[ $JSON == 1 ]]; then
    printf '{"status":"%s","area":"%s","message":"%s","fix":"%s"}\n' \
      "$status" "$(json "$area")" "$(json "$message")" "$(json "$fix")"
    return
  fi
  local color=$BOLD
  [[ $status == FAIL ]] && color=$RED
  [[ $status == PASS || $status == SKIP ]] && color=''
  printf '%s%-4s%s  %-9s %s\n' "$color" "$status" "$RESET" "$area" "$message"
  if [[ -n $fix && ($status == FAIL || $status == WARN) ]]; then printf '                Fix: %s\n' "$fix"; fi
}

json() {
  local s=${1//\\/\\\\}
  s=${s//\"/\\\"}
  s=${s//$'\n'/ }
  s=${s//$'\t'/ }
  printf '%s' "$s"
}

have() { command -v "$1" >/dev/null 2>&1; }
# Join lines into "a, b, c", at most 8 of them.
list() { awk 'NF { n++; if (n <= 8) s = s (n > 1 ? ", " : "") $0 } END { if (n > 8) s = s " and " n - 8 " more"; print s }'; }

check_ssh() {
  local conf
  have sshd || [[ -x /usr/sbin/sshd ]] || { result SKIP ssh "No SSH server installed"; return; }
  # sshd -T prints the settings that really apply, with every include resolved.
  if ! conf=$(PATH=$PATH:/usr/sbin sshd -T 2>/dev/null) || [[ -z $conf ]]; then
    result SKIP ssh "Cannot read the effective SSH settings (run as root)"
    return
  fi
  value() { awk -v k="$1" '$1 == k { print $2; exit }' <<<"$conf"; }

  case $(value permitrootlogin) in
    no) result PASS ssh "Root cannot log in" ;;
    yes) result FAIL ssh "Root can log in with a password" "Set PermitRootLogin no (see harden-ssh.sh)" ;;
    *) result WARN ssh "Root can log in with a key" "Set PermitRootLogin no and use sudo" ;;
  esac
  if [[ $(value passwordauthentication) == no ]]; then
    result PASS ssh "Password login is off"
  else
    result FAIL ssh "Password login is on, so passwords can be guessed" "Use keys and set PasswordAuthentication no (see harden-ssh.sh)"
  fi
  if [[ $(value permitemptypasswords) == yes ]]; then
    result FAIL ssh "Empty passwords are accepted" "Set PermitEmptyPasswords no"
  fi
  if [[ $(value x11forwarding) == yes ]]; then
    result WARN ssh "X11 forwarding is on" "Set X11Forwarding no unless you need it"
  fi
  local tries
  tries=$(value maxauthtries)
  if [[ ${tries:-6} -gt 4 ]]; then result WARN ssh "$tries login attempts per connection" "Set MaxAuthTries 4"; fi
  local weak
  weak=$(value ciphers | tr ',' '\n' | grep -E 'cbc|arcfour|3des' | list)
  if [[ -n $weak ]]; then result WARN ssh "Weak ciphers are enabled: $weak" "Remove them from Ciphers in sshd_config"; fi
}

check_users() {
  local found
  found=$(awk -F: '$3 == 0 && $1 != "root" { print $1 }' /etc/passwd | list)
  if [[ -n $found ]]; then
    result FAIL users "Other accounts have root's user ID: $found" "Give them their own ID, or remove them"
  else
    result PASS users "Only root has user ID 0"
  fi

  if [[ -r /etc/shadow ]]; then
    found=$(awk -F: '$2 == "" { print $1 }' /etc/shadow | list)
    if [[ -n $found ]]; then
      result FAIL users "Accounts without a password: $found" "Lock them with: passwd -l NAME"
    else
      result PASS users "No account has an empty password"
    fi
  else
    result SKIP users "Cannot read /etc/shadow (run as root)"
  fi

  if [[ -r /etc/sudoers ]]; then
    found=$(grep -rhE '^[^#]*NOPASSWD' /etc/sudoers /etc/sudoers.d 2>/dev/null | awk '{ print $1 }' | sort -u | list)
    if [[ -n $found ]]; then
      result WARN users "sudo without a password: $found" "Remove NOPASSWD if a person uses the account"
    else
      result PASS users "sudo always asks for a password"
    fi
  else
    result SKIP users "Cannot read /etc/sudoers (run as root)"
  fi

  found=$(getent group docker | cut -d: -f4)
  if [[ -n $found ]]; then
    result WARN users "Members of the docker group can become root: ${found//,/, }" "Remove people who do not need it: gpasswd -d NAME docker"
  fi
}

check_firewall() {
  if have firewall-cmd && firewall-cmd --state >/dev/null 2>&1; then
    result PASS firewall "firewalld is running"
  elif have ufw && ufw status 2>/dev/null | grep -q 'Status: active'; then
    result PASS firewall "ufw is active"
  elif [[ $EUID != 0 ]]; then
    result SKIP firewall "Cannot read firewall rules (run as root)"
  elif have nft && nft list ruleset 2>/dev/null | awk '
      /chain / { input = 0 }
      /hook input/ { input = 1; if (/policy drop/) found = 1 }
      input && /(^|[ \t])(drop|reject)/ { found = 1 }
      END { exit !found }'; then
    result PASS firewall "nftables has blocking rules"
  elif have iptables && iptables -S INPUT 2>/dev/null | grep -qE -- '-P INPUT DROP|-j (DROP|REJECT)'; then
    result PASS firewall "iptables has blocking rules"
  else
    result FAIL firewall "No firewall is active on this server" "Turn on firewalld or ufw, and allow SSH first"
  fi
}

check_ports() {
  have ss || { result SKIP ports "ss is not installed"; return; }
  local open risky='' port name
  # Local addresses that are reachable from other machines.
  open=$(ss -H -tln | awk '{ print $4 }' | grep -vE '^(127\.|\[::1\]|\[::ffff:127\.)' | sed -E 's/.*:([0-9]+)$/\1/' | sort -nu)
  while read -r port name; do
    if grep -qx "$port" <<<"$open"; then risky+="$name ($port)"$'\n'; fi
  done <<'EOF'
23 Telnet
111 RPC
2049 NFS
2375 Docker-API-without-TLS
2379 etcd
3306 MySQL
5432 PostgreSQL
5601 Kibana
5900 VNC
6379 Redis
8500 Consul
9200 Elasticsearch
10250 kubelet
11211 Memcached
15672 RabbitMQ-admin
27017 MongoDB
EOF
  if [[ -n $risky ]]; then
    result FAIL ports "Listening on all addresses: $(list <<<"$risky")" "Bind them to 127.0.0.1 or a private address, or block them in the firewall"
  else
    result PASS ports "No database or admin port listens on all addresses"
  fi
  if [[ -n $open ]]; then result PASS ports "Reachable TCP ports: $(list <<<"$open")"; fi
}

check_updates() {
  if [[ -f /var/run/reboot-required ]] || { have needs-restarting && ! needs-restarting -r >/dev/null 2>&1; }; then
    result WARN updates "An update is waiting for a reboot" "Reboot when it suits you"
  fi
  local auto=0
  if have systemctl; then
    if systemctl is-enabled --quiet unattended-upgrades 2>/dev/null; then auto=1; fi
    if systemctl list-timers --all 2>/dev/null | grep -qE 'dnf-automatic|yum-cron|apk-autoupdate'; then auto=1; fi
  fi
  if [[ $auto == 1 ]]; then
    result PASS updates "Automatic updates are set up"
  else
    result WARN updates "Security updates are not installed automatically" "Set up unattended-upgrades (apt) or dnf-automatic (dnf)"
  fi
  if have apt-get; then
    local n
    n=$(apt-get -s -o Debug::NoLocking=true dist-upgrade 2>/dev/null | grep -c '^Inst.*[Ss]ecurity')
    if [[ $n -gt 0 ]]; then
      result FAIL updates "$n security update(s) are waiting" "apt-get update && apt-get upgrade"
    else
      result PASS updates "No known security update is waiting"
    fi
  elif have dnf; then
    local n
    n=$(dnf -C -q updateinfo list --security 2>/dev/null | grep -cE '(Important|Critical)')
    if [[ $n -gt 0 ]]; then
      result FAIL updates "$n important security update(s) are waiting" "dnf upgrade --security"
    else
      result PASS updates "No important security update in the local cache"
    fi
  fi
}

check_kernel() {
  local key want op have_value
  while read -r key op want; do
    have_value=$(sysctl -n "$key" 2>/dev/null) || continue
    if [[ $op == eq && $have_value == "$want" ]] || [[ $op == ge && $have_value -ge $want ]]; then
      result PASS kernel "$key = $have_value"
    else
      result WARN kernel "$key = $have_value" "echo '$key = $want' > /etc/sysctl.d/90-hardening.conf && sysctl --system"
    fi
  done <<'EOF'
kernel.randomize_va_space eq 2
kernel.kptr_restrict ge 1
kernel.dmesg_restrict eq 1
fs.protected_symlinks eq 1
fs.protected_hardlinks eq 1
net.ipv4.tcp_syncookies ge 1
net.ipv4.conf.all.accept_redirects eq 0
net.ipv4.conf.all.accept_source_route eq 0
EOF
  if have getenforce; then
    case $(getenforce) in
      Enforcing) result PASS kernel "SELinux is enforcing" ;;
      *) result FAIL kernel "SELinux is $(getenforce)" "Set SELINUX=enforcing in /etc/selinux/config" ;;
    esac
  elif [[ -d /sys/kernel/security/apparmor ]]; then
    result PASS kernel "AppArmor is loaded"
  else
    result WARN kernel "Neither SELinux nor AppArmor is active" "Install and enable the one your distro uses"
  fi
}

check_files() {
  local found mode
  for f in /etc/shadow /etc/gshadow; do
    [[ -e $f ]] || continue
    mode=$(stat -c %a "$f")
    if (( (8#$mode & 8#007) != 0 )); then
      result FAIL files "$f can be read by everyone ($mode)" "chmod o= $f"
    else
      result PASS files "$f is private"
    fi
  done
  found=$(find /etc /usr/bin /usr/sbin /usr/local -xdev -type f -perm -0002 2>/dev/null | list)
  if [[ -n $found ]]; then
    result FAIL files "System files that anyone can change: $found" "chmod o-w FILE"
  else
    result PASS files "No system file is writable by everyone"
  fi
  found=$(find /home /tmp /var/tmp /opt /srv /usr/local -xdev -type f \( -perm -4000 -o -perm -2000 \) 2>/dev/null | list)
  if [[ -n $found ]]; then
    result FAIL files "SUID or SGID programs in unusual places: $found" "Check where they came from, then: chmod u-s,g-s FILE"
  else
    result PASS files "No SUID programs in unusual places"
  fi
  if [[ -S /var/run/docker.sock ]]; then
    mode=$(stat -Lc %a /var/run/docker.sock)
    if (( (8#$mode & 8#006) != 0 )); then
      result FAIL files "Every user can control Docker ($mode on docker.sock)" "chmod 660 /var/run/docker.sock"
    fi
  fi
}

check_system() {
  local full
  full=$(df -P -x tmpfs -x devtmpfs -x overlay -x squashfs 2>/dev/null | awk 'NR > 1 && int($5) >= 90 { print $6 " " $5 }' | list)
  if [[ -n $full ]]; then
    result WARN system "Almost full: $full" "Free some space before logs or updates fail"
  else
    result PASS system "Disks have free space"
  fi
  if have timedatectl; then
    if [[ $(timedatectl show -p NTPSynchronized --value 2>/dev/null) == yes ]]; then
      result PASS system "The clock is synchronised"
    else
      result WARN system "The clock is not synchronised" "timedatectl set-ntp true"
    fi
  fi
}

main() {
  while [[ $# -gt 0 ]]; do
    case $1 in
      --json) JSON=1 ;;
      --quiet) QUIET=1 ;;
      -h | --help) usage; exit 0 ;;
      *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
    esac
    shift
  done
  if [[ -t 1 && -z ${NO_COLOR:-} ]]; then BOLD=$'\e[1m' RED=$'\e[1;31m' RESET=$'\e[0m'; fi
  if [[ $JSON == 0 ]]; then
    echo "Security check of $(uname -n), $(date '+%Y-%m-%d %H:%M')"
    if [[ $EUID != 0 ]]; then echo "Not running as root, so some checks are skipped."; fi
    echo
  fi
  check_ssh
  check_users
  check_firewall
  check_ports
  check_updates
  check_kernel
  check_files
  check_system
  if [[ $JSON == 0 ]]; then printf '\n%d failed, %d warnings, %d passed, %d skipped\n' "$FAIL" "$WARN" "$PASS" "$SKIP"; fi
  [[ $FAIL == 0 ]]
}

main "$@"
