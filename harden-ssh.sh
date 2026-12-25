#!/usr/bin/env bash
# harden-ssh.sh - lock down the SSH server without locking yourself out.
#
#   sudo ./harden-ssh.sh                 # show what would change
#   sudo ./harden-ssh.sh --apply         # change it
#   sudo ./harden-ssh.sh --rollback      # undo
#
# It refuses to turn off passwords unless an account that can log in has an SSH
# key, tests the new settings before using them, and reloads the server instead
# of restarting it, so open sessions stay connected.
set -euo pipefail

MAIN=/etc/ssh/sshd_config
DROPIN=/etc/ssh/sshd_config.d/00-hardening.conf
BACKUP=/etc/ssh/sshd_config.before-hardening
BEGIN='# BEGIN harden-ssh.sh'
END='# END harden-ssh.sh'

APPLY=0 ROLLBACK=0 KEEP_PASSWORDS=0 ALLOW_USERS=""

info() { printf '[INFO] %s\n' "$*"; }
warn() { printf '[WARN] %s\n' "$*" >&2; }
die() { printf '[ERROR] %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'EOF'
Usage: harden-ssh.sh [options]

  --apply               Make the changes (without it, only show them)
  --rollback            Remove the changes made by this script
  --keep-passwords      Leave password login as it is
  --allow-users "a b"   Only let these users log in
  -h, --help            Show this help
EOF
}

# Users that can log in right now and have at least one SSH key.
users_with_keys() {
  local name uid home shell file
  while IFS=: read -r name _ uid _ _ home shell; do
    [[ $uid == 0 || $uid -ge 1000 ]] || continue
    [[ $shell != */nologin && $shell != */false ]] || continue
    for file in "$home/.ssh/authorized_keys" "$home/.ssh/authorized_keys2"; do
      if [[ -f $file ]] && grep -qE '^[^#]*(ssh-(rsa|ed25519)|ecdsa-sha2-|sk-(ssh|ecdsa)-)' "$file"; then
        echo "$name"
        break
      fi
    done
  done < <(getent passwd)
}

can_sudo() {
  case " $(id -nG "$1") " in *' sudo '* | *' wheel '* | *' admin '*) return 0 ;; esac
  [[ $(sudo -l -U "$1" 2>/dev/null) == *'may run'* ]]
}

reload_ssh() {
  local unit
  if [[ -d /run/systemd/system ]]; then
    for unit in sshd ssh; do
      if systemctl is-active --quiet "$unit"; then
        systemctl reload "$unit"
        return
      fi
    done
    # Ubuntu 22.10 and later start sshd per connection, which reads new settings anyway.
    if systemctl is-active --quiet ssh.socket; then return; fi
  elif command -v rc-service >/dev/null; then
    rc-service sshd reload
    return
  elif [[ -f /run/sshd.pid ]]; then
    kill -HUP "$(cat /run/sshd.pid)"
    return
  fi
  warn "The SSH server is not running, so there was nothing to reload."
}

strip_block() { sed "/^$BEGIN\$/,/^$END\$/d" "$1"; }

uses_dropins() {
  [[ -d /etc/ssh/sshd_config.d ]] && grep -qiE '^\s*Include\s+/etc/ssh/sshd_config\.d/' "$MAIN"
}

rollback() {
  if [[ ! -f $DROPIN ]] && ! grep -q "^$BEGIN\$" "$MAIN"; then
    info "Nothing to undo."
    return
  fi
  rm -f "$DROPIN"
  if grep -q "^$BEGIN\$" "$MAIN"; then
    strip_block "$MAIN" >"$MAIN.new"
    cat "$MAIN.new" >"$MAIN" # keeps owner, mode and SELinux label
    rm -f "$MAIN.new"
  fi
  sshd -t || die "The original settings are not valid. Check $MAIN by hand. A backup is in $BACKUP."
  reload_ssh
  info "Removed the hardening settings."
}

main() {
  while [[ $# -gt 0 ]]; do
    case $1 in
      --apply) APPLY=1 ;;
      --rollback) ROLLBACK=1 ;;
      --keep-passwords) KEEP_PASSWORDS=1 ;;
      --allow-users) [[ $# -ge 2 ]] || die "--allow-users needs a list of names"; ALLOW_USERS=$2; shift ;;
      -h | --help) usage; exit 0 ;;
      *) die "Unknown option: $1 (try --help)" ;;
    esac
    shift
  done
  [[ $EUID == 0 ]] || die "Run this with sudo."
  PATH=$PATH:/usr/sbin:/sbin
  command -v sshd >/dev/null || die "No SSH server is installed."
  if [[ $ROLLBACK == 1 ]]; then rollback; exit 0; fi
  mkdir -p /run/sshd # sshd -t needs it, and it is missing until the first start
  sshd -t || die "The current SSH settings are already broken. Fix the error above first."

  local with_keys admins=() user root_login=no
  mapfile -t with_keys < <(users_with_keys)
  for user in $ALLOW_USERS; do id "$user" >/dev/null 2>&1 || die "User $user does not exist."; done
  for user in "${with_keys[@]}"; do
    if [[ -n $ALLOW_USERS && " $ALLOW_USERS " != *" $user "* ]]; then continue; fi
    if [[ $user != root ]] && can_sudo "$user"; then admins+=("$user"); fi
  done

  if [[ ${#admins[@]} == 0 && $KEEP_PASSWORDS == 0 ]]; then
    if [[ " ${with_keys[*]} " == *" root "* && ( -z $ALLOW_USERS || " $ALLOW_USERS " == *" root "* ) ]]; then
      root_login=prohibit-password
      warn "Only root has an SSH key, so root may still log in with that key."
      warn "Better: create a user with sudo rights and a key, then run this again."
    else
      die "No admin account has an SSH key, so you would lock yourself out.
        Add one from your own computer with: ssh-copy-id USER@SERVER
        Or run this again with --keep-passwords."
    fi
  fi

  local settings
  settings="PermitRootLogin $root_login
PermitEmptyPasswords no
MaxAuthTries 4
LoginGraceTime 30
X11Forwarding no
ClientAliveInterval 300
ClientAliveCountMax 2"
  if [[ $KEEP_PASSWORDS == 0 ]]; then
    settings+=$'\nPasswordAuthentication no\nKbdInteractiveAuthentication no'
  fi
  if [[ -n $ALLOW_USERS ]]; then settings+=$'\n'"AllowUsers $ALLOW_USERS"; fi

  local current key value now changes=0
  current=$(sshd -T)
  echo "Setting                         Now                  New"
  while read -r key value; do
    now=$(awk -v k="${key,,}" '$1 == k { $1 = ""; print substr($0, 2); exit }' <<<"$current")
    [[ $now == without-password ]] && now=prohibit-password
    if [[ $now == "$value" ]]; then continue; fi
    printf '%-31s %-20s %s\n' "$key" "${now:-not set}" "$value"
    changes=$((changes + 1))
  done <<<"$settings"
  if [[ $changes == 0 ]]; then echo "Everything is already set."; exit 0; fi
  if [[ ${#admins[@]} -gt 0 ]]; then echo; info "Can still log in with a key: ${admins[*]}"; fi
  if [[ $APPLY == 0 ]]; then
    echo
    info "Nothing was changed. Run again with --apply to do it."
    exit 0
  fi

  [[ -f $BACKUP ]] || cp -p "$MAIN" "$BACKUP"
  if uses_dropins; then
    # sshd keeps the first value it reads, so 00- wins over cloud-init's 50-.
    printf '# Written by harden-ssh.sh. Undo with: harden-ssh.sh --rollback\n%s\n' "$settings" >"$DROPIN"
    chmod 0600 "$DROPIN"
  else
    { printf '%s\n%s\n%s\n' "$BEGIN" "$settings" "$END"; strip_block "$MAIN"; } >"$MAIN.new"
    cat "$MAIN.new" >"$MAIN"
    rm -f "$MAIN.new"
  fi

  if ! sshd -t; then
    warn "The new settings are not valid here. Putting the old ones back."
    rollback
    exit 1
  fi
  local after
  after=$(sshd -T)
  if [[ $KEEP_PASSWORDS == 0 ]] && ! grep -qx 'passwordauthentication no' <<<"$after"; then
    warn "Another file overrides these settings. Putting the old ones back."
    rollback
    exit 1
  fi
  reload_ssh
  echo
  info "Done. Keep this session open, and test a login in a second window now."
  info "If it does not work, run: sudo $0 --rollback"
}

main "$@"
