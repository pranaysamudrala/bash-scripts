#!/usr/bin/env bash
# docker-audit.sh - find risky settings in running containers and the daemon.
#
#   ./docker-audit.sh            # all running containers
#   ./docker-audit.sh web db     # only these
#   ./docker-audit.sh --json
#
# Read-only. Exit code: 0 no failures, 1 at least one FAIL, 2 cannot run.
# No pipefail: "x | grep -q y" would then fail at random when grep stops early,
# and an audit must not report a missing firewall that is there.
set -u

JSON=0
FAIL=0 WARN=0
RED='' BOLD='' RESET=''

json() {
  local s=${1//\\/\\\\}
  printf '%s' "${s//\"/\\\"}"
}

# result STATUS TARGET MESSAGE FIX
result() {
  if [[ $1 == FAIL ]]; then FAIL=$((FAIL + 1)); else WARN=$((WARN + 1)); fi
  if [[ $JSON == 1 ]]; then
    printf '{"status":"%s","target":"%s","message":"%s","fix":"%s"}\n' "$1" "$(json "$2")" "$(json "$3")" "$(json "$4")"
  else
    local color=$BOLD
    [[ $1 == FAIL ]] && color=$RED
    printf '  %s%s%s  %s\n        Fix: %s\n' "$color" "$1" "$RESET" "$3" "$4"
  fi
}

check_container() {
  local id=$1 name image user privileged network pid memory pids health restarts caps sec before
  # One value per line. Unlike a table, this survives empty values.
  mapfile -t v < <(docker inspect --type container --format '{{.Name}}
{{.Config.Image}}
{{.Config.User}}
{{.HostConfig.Privileged}}
{{.HostConfig.NetworkMode}}
{{.HostConfig.PidMode}}
{{.HostConfig.Memory}}
{{with .HostConfig.PidsLimit}}{{.}}{{else}}0{{end}}
{{if .Config.Healthcheck}}yes{{else}}no{{end}}
{{.RestartCount}}
{{range .HostConfig.CapAdd}}{{.}} {{end}}
{{range .HostConfig.SecurityOpt}}{{.}} {{end}}' "$id")
  name=${v[0]#/} image=${v[1]} user=${v[2]} privileged=${v[3]} network=${v[4]} pid=${v[5]}
  memory=${v[6]} pids=${v[7]} health=${v[8]} restarts=${v[9]} caps=${v[10]:-} sec=${v[11]:-}
  before=$((FAIL + WARN))
  [[ $JSON == 1 ]] || printf '\n%s%s%s (%s)\n' "$BOLD" "$name" "$RESET" "$image"

  if [[ $privileged == true ]]; then
    result FAIL "$name" "Runs privileged, which equals root on the host" "Remove --privileged and add single capabilities with --cap-add"
  fi
  if [[ $network == host ]]; then
    result WARN "$name" "Shares the network of the host" "Use a bridge network and publish only the ports you need"
  fi
  if [[ $pid == host ]]; then
    result FAIL "$name" "Can see and signal every process on the host" "Remove --pid=host"
  fi
  if [[ $caps =~ (SYS_ADMIN|SYS_PTRACE|SYS_MODULE|NET_ADMIN|DAC_READ_SEARCH|SYS_RAWIO|ALL) ]]; then
    result FAIL "$name" "Has powerful capabilities: ${caps% }" "Drop them, or start from --cap-drop=ALL"
  fi
  if [[ $sec =~ (seccomp|apparmor)[=:]unconfined ]]; then
    result FAIL "$name" "A kernel protection is turned off: ${sec% }" "Remove the unconfined --security-opt"
  fi
  case ${user%%:*} in
    '' | root | 0) result WARN "$name" "Runs as root" "Set USER in the Dockerfile, or use --user 1000:1000" ;;
  esac
  if [[ $sec != *no-new-privileges* || $sec == *no-new-privileges=false* ]]; then
    result WARN "$name" "Processes may gain more rights (SUID)" "Add --security-opt no-new-privileges"
  fi

  local source rw
  while IFS='|' read -r source rw; do
    case $source in
      '') ;;
      */docker.sock | */containerd.sock | */podman.sock)
        result FAIL "$name" "Has the container runtime socket, so it controls the host" "Remove the mount, or put a filtering proxy in front" ;;
      / | /etc | /root | /boot | /proc | /sys | /var/run | /run | /var/lib/docker | /home)
        if [[ $rw == true ]]; then
          result FAIL "$name" "Can write to $source on the host" "Mount only the folder it needs, with :ro"
        else
          result WARN "$name" "Can read $source on the host" "Mount only the folder it needs"
        fi ;;
    esac
  done < <(docker inspect --type container --format '{{range .Mounts}}{{if eq .Type "bind"}}{{.Source}}|{{.RW}}{{println}}{{end}}{{end}}' "$id")

  local open
  open=$(docker port "$id" 2>/dev/null | awk '$3 ~ /^(0\.0\.0\.0|\[::\]):/ { sub(/.*:/, "", $3); print $3 }' | sort -nu | xargs)
  if [[ -n $open ]]; then
    result WARN "$name" "Published on every address: ${open// /, }. Docker bypasses ufw for these" "Use -p 127.0.0.1:PORT:PORT behind a reverse proxy"
  fi

  local secrets
  secrets=$(docker inspect --type container --format '{{range .Config.Env}}{{println .}}{{end}}' "$id" |
    grep -iE '^[A-Z0-9_]*(PASSWORD|PASSWD|SECRET|TOKEN|API_?KEY|PRIVATE_KEY|ACCESS_KEY)[A-Z0-9_]*=.' | cut -d= -f1 | grep -viE '_(FILE|PATH)$' | xargs)
  if [[ -n $secrets ]]; then # names only, never the values
    result WARN "$name" "Secrets in environment variables: ${secrets// /, }" "Use Docker secrets or a mounted file"
  fi

  if [[ $memory == 0 ]]; then result WARN "$name" "No memory limit" "Add --memory, for example --memory=512m"; fi
  if [[ $pids -le 0 ]]; then result WARN "$name" "No limit on the number of processes" "Add --pids-limit=200"; fi
  if [[ $health == no ]]; then result WARN "$name" "No health check" "Add HEALTHCHECK to the Dockerfile"; fi
  if [[ $image != *@sha256:* && ($image == *:latest || ! ${image##*/} == *:*) ]]; then
    result WARN "$name" "Uses the latest tag, which changes without notice" "Pin a version"
  fi
  if [[ $restarts -gt 5 ]]; then result WARN "$name" "Restarted $restarts times" "Read: docker logs $name"; fi
  if [[ $((FAIL + WARN)) == "$before" && $JSON == 0 ]]; then echo "  Nothing found"; fi
}

check_daemon() {
  local before=$((FAIL + WARN)) security
  [[ $JSON == 1 ]] || printf '%sDocker daemon%s (%s)\n' "$BOLD" "$RESET" "$(docker version --format '{{.Server.Version}}')"
  if command -v ss >/dev/null && ss -H -tln 2>/dev/null | awk '{ print $4 }' | grep -vE '^(127\.|\[::1\])' | grep -q ':2375$'; then
    result FAIL daemon "The API is open to the network without TLS" "Remove tcp://0.0.0.0:2375, use SSH: docker -H ssh://user@host"
  fi
  security=$(docker info --format '{{range .SecurityOptions}}{{.}} {{end}}')
  if [[ $security != *seccomp* ]]; then result FAIL daemon "seccomp is not active" "Use a kernel with seccomp and the default profile"; fi
  if [[ $security == *'seccomp,profile=unconfined'* ]]; then result FAIL daemon "seccomp runs without a profile" "Remove seccomp-profile from daemon.json"; fi
  if [[ $(docker info --format '{{.LiveRestoreEnabled}}') != true ]]; then
    result WARN daemon "Containers stop when the daemon restarts" 'Set "live-restore": true in /etc/docker/daemon.json'
  fi
  if [[ $(docker info --format '{{.LoggingDriver}}') == json-file ]] && ! grep -qs 'max-size' /etc/docker/daemon.json; then
    result WARN daemon "Container logs can fill the disk" 'Set "log-driver": "local", or "log-opts": {"max-size": "10m", "max-file": "3"}'
  fi
  if [[ $((FAIL + WARN)) == "$before" && $JSON == 0 ]]; then echo "  Nothing found"; fi
}

main() {
  local targets=() ids id
  while [[ $# -gt 0 ]]; do
    case $1 in
      --json) JSON=1 ;;
      -h | --help) sed -n '2,8s/^# \{0,1\}//p' "$0"; exit 0 ;;
      -*) echo "Unknown option: $1" >&2; exit 2 ;;
      *) targets+=("$1") ;;
    esac
    shift
  done
  if [[ -t 1 && -z ${NO_COLOR:-} ]]; then BOLD=$'\e[1m' RED=$'\e[1;31m' RESET=$'\e[0m'; fi
  command -v docker >/dev/null || { echo "docker is not installed" >&2; exit 2; }
  docker info >/dev/null 2>&1 || { echo "Cannot reach the Docker daemon. Is it running, and may you use it?" >&2; exit 2; }

  if [[ ${#targets[@]} -gt 0 ]]; then
    for id in "${targets[@]}"; do
      docker inspect --type container "$id" >/dev/null 2>&1 || { echo "No container named $id" >&2; exit 2; }
    done
    ids=("${targets[@]}")
  else
    check_daemon
    mapfile -t ids < <(docker ps -q)
  fi
  for id in "${ids[@]}"; do check_container "$id"; done
  if [[ $JSON == 0 ]]; then printf '\n%d container(s) checked: %d failed, %d warnings\n' "${#ids[@]}" "$FAIL" "$WARN"; fi
  [[ $FAIL == 0 ]]
}

main "$@"
