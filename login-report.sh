#!/usr/bin/env bash
# login-report.sh - who logs in over SSH, and who is trying to break in.
#
#   sudo ./login-report.sh                       # the last 24 hours
#   sudo ./login-report.sh --since '7 days ago'
#   ./login-report.sh --file /var/log/auth.log   # a log file instead
#
# Read-only. Works with systemd's journal, /var/log/auth.log and /var/log/secure.
set -uo pipefail

SINCE='24 hours ago' FILE='' TOP=10

usage() { sed -n '2,8s/^# \{0,1\}//p' "$0"; echo "Options: --since TIME, --file FILE, --top N, --help"; }
die() { printf '[ERROR] %s\n' "$*" >&2; exit 2; }

read_log() {
  if [[ -n $FILE ]]; then
    case $FILE in
      *.gz) gzip -dc "$FILE" ;;
      *) cat "$FILE" ;;
    esac
  else
    journalctl --quiet --no-pager --since "$SINCE" -o short-iso _COMM=sshd + _COMM=sshd-session + _COMM=sshd-auth + _COMM=sudo
  fi
}

# Count equal lines from stdin and show the most frequent.
top() {
  local out
  out=$(sort | uniq -c | sort -rn | head -n "$TOP")
  if [[ -n $out ]]; then echo "$out"; else echo "      none"; fi
}

main() {
  while [[ $# -gt 0 ]]; do
    case $1 in
      --since) [[ $# -ge 2 ]] || die "--since needs a time"; SINCE=$2; shift ;;
      --file) [[ -r ${2:-} ]] || die "Cannot read '${2:-}'"; FILE=$2; shift ;;
      --top) [[ ${2:-} =~ ^[0-9]+$ ]] || die "--top needs a number"; TOP=$2; shift ;;
      -h | --help) usage; exit 0 ;;
      *) die "Unknown option: $1 (try --help)" ;;
    esac
    shift
  done
  if [[ -z $FILE ]] && ! { command -v journalctl >/dev/null && [[ -d /run/systemd/system ]]; }; then
    for FILE in /var/log/auth.log /var/log/secure ''; do [[ -r $FILE ]] && break; done
    [[ -n $FILE ]] || die "No journal and no readable log. Run as root, or use --file."
    echo "No journal here, so this covers all of $FILE."
  elif [[ -z $FILE && $EUID != 0 ]]; then
    echo "Not running as root, so some entries may be missing." >&2
  fi

  local log failed
  log=$(read_log) || die "Cannot read the log."
  # A name chosen by the attacker can contain anything, even " from 1.2.3.4".
  # So take the address and port from the end of the line, never from the middle.
  failed=$(grep -E 'sshd[^ ]*: (Failed [a-z-]+ for |Invalid user )' <<<"$log" | sed -nE 's/.* from ([0-9a-fA-F.:]+) port [0-9]+( ssh2)?$/\1/p')

  if [[ -n $FILE ]]; then echo "SSH report for $FILE"; else echo "SSH report since $SINCE"; fi
  printf '\nSuccessful logins (count, user, address, method)\n'
  sed -nE 's/.*sshd[^ ]*: Accepted ([a-z-]+) for ([^ ]+) from ([0-9a-fA-F.:]+) port .*/\2  \3  \1/p' <<<"$log" | top

  printf '\nFailed attempts: %s, from %s address(es)\n' "$(grep -c . <<<"$failed")" "$(sort -u <<<"$failed" | grep -c .)"
  grep . <<<"$failed" | top

  printf '\nNames they tried\n'
  sed -nE 's/.*sshd[^ ]*: Failed [a-z-]+ for (invalid user )?(.*) from [0-9a-fA-F.:]+ port [0-9]+( ssh2)?$/\2/p' <<<"$log" | tr -cd '[:print:]\n' | top

  # The part worth acting on: an address that failed often and then got in.
  local broke_in
  broke_in=$(comm -12 \
    <(grep . <<<"$failed" | sort | uniq -c | awk '$1 >= 5 { print $2 }' | sort) \
    <(sed -nE 's/.*sshd[^ ]*: Accepted password for [^ ]+ from ([0-9a-fA-F.:]+) port .*/\1/p' <<<"$log" | sort -u))
  if [[ -n $broke_in ]]; then
    printf '\nWARNING: these failed 5 times or more, then logged in with a password. Check them:\n%s\n' "$broke_in"
  fi

  printf '\nFailed sudo\n'
  sed -nE 's/.*sudo[^ ]*: +([^ ]+) : .*(incorrect password attempts?|NOT in sudoers|command not allowed).*/\1: \2/p' <<<"$log" | top

  if [[ $(grep -c 'Accepted password' <<<"$log") -gt 0 || $(grep -c . <<<"$failed") -gt 100 ]]; then
    printf '\nTip: turn off password logins with harden-ssh.sh\n'
  fi
}

main "$@"
