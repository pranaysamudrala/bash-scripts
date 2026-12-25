#!/usr/bin/env bash
# tls-check.sh - check TLS certificates before they expire.
#
#   ./tls-check.sh example.com api.example.com:8443
#   ./tls-check.sh --file hosts.txt --days 30
#
# Checks expiry, trust, host name and old protocol versions. Good for cron.
# Exit code: 0 all fine, 1 a problem or a certificate that expires soon, 2 bad usage.
set -uo pipefail

DAYS=21 TIMEOUT=10 BAD=0
HOSTS=()

usage() {
  cat <<'EOF'
Usage: tls-check.sh [options] host[:port] ...

  --file FILE    Read hosts from FILE, one per line (# starts a comment)
  --days N       Warn when a certificate expires within N days (default: 21)
  --timeout N    Seconds to wait for each connection (default: 10)
  -h, --help     Show this help
EOF
}

die() { printf '[ERROR] %s\n' "$*" >&2; exit 2; }

connect() { timeout "$TIMEOUT" openssl s_client -connect "$1:$2" -servername "$1" "${@:3}" </dev/null 2>&1; }

row() { printf '%-5s %-38s %-12s %s\n' "$@"; }

check_host() {
  local target=$1 host port out cert end left problems=() status=OK verify proto
  host=${target%:*} port=${target##*:}
  if [[ $target != *:* ]]; then host=$target port=443; fi
  if [[ ! $host =~ ^[A-Za-z0-9._-]+$ || ! $port =~ ^[0-9]+$ ]]; then
    row FAIL "$target" - "not a valid host:port"
    BAD=1
    return
  fi

  out=$(connect "$host" "$port" -verify_hostname "$host" -showcerts)
  cert=$(sed -n '/-----BEGIN CERTIFICATE-----/,/-----END CERTIFICATE-----/{p;/-----END/q}' <<<"$out")
  if [[ -z $cert ]]; then
    row FAIL "$target" - "no TLS connection"
    BAD=1
    return
  fi

  end=$(openssl x509 -noout -enddate <<<"$cert" | cut -d= -f2)
  left=$((($(date -d "$end" +%s) - $(date +%s)) / 86400))
  verify=$(sed -n 's/^ *Verify return code: [0-9]* (\(.*\))$/\1/p' <<<"$out" | tail -n1)

  if ! openssl x509 -noout -checkend 0 <<<"$cert" >/dev/null; then
    problems+=("expired")
    status=FAIL
  elif [[ $left -le $DAYS ]]; then
    problems+=("expires soon")
    status=WARN
  fi
  if [[ -n $verify && $verify != ok && $verify != *expired* ]]; then
    problems+=("$verify")
    status=FAIL
  fi
  # Only a completed handshake counts. Many OpenSSL builds cannot speak the old
  # versions themselves, and then this finds nothing.
  for proto in tls1 tls1_1; do
    if connect "$host" "$port" "-$proto" -cipher 'ALL:@SECLEVEL=0' | grep -E '^ *Cipher *: [A-Z0-9]' | grep -v '0000' >/dev/null; then
      problems+=("accepts ${proto/tls1_1/TLS 1.1}")
      problems[-1]=${problems[-1]/tls1/TLS 1.0}
      if [[ $status == OK ]]; then status=WARN; fi
    fi
  done

  if [[ $status != OK ]]; then BAD=1; fi
  local note
  note=$(printf '%s, ' "${problems[@]:-}")
  row "$status" "$target" "$left days" "${note%, }"
}

main() {
  local file line
  while [[ $# -gt 0 ]]; do
    case $1 in
      --file)
        [[ $# -ge 2 ]] || die "--file needs a file name"
        file=$2
        [[ -r $file ]] || die "Cannot read $file"
        while read -r line || [[ -n $line ]]; do
          line=${line%%#*}
          line=${line//[[:space:]]/}
          if [[ -n $line ]]; then HOSTS+=("$line"); fi
        done <"$file"
        shift
        ;;
      --days | --timeout)
        [[ ${2:-} =~ ^[0-9]+$ ]] || die "$1 needs a number"
        if [[ $1 == --days ]]; then DAYS=$2; else TIMEOUT=$2; fi
        shift
        ;;
      -h | --help) usage; exit 0 ;;
      -*) die "Unknown option: $1 (try --help)" ;;
      *) line=${1#https://}; HOSTS+=("${line%%/*}") ;;
    esac
    shift
  done
  [[ ${#HOSTS[@]} -gt 0 ]] || { usage >&2; exit 2; }
  command -v openssl >/dev/null || die "openssl is not installed."
  row STATE HOST EXPIRES NOTES
  for line in "${HOSTS[@]}"; do check_host "$line"; done
  exit "$BAD"
}

main "$@"
