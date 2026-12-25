#!/usr/bin/env bash
# scan-repo.sh - run the usual security checks on a code folder.
#
#   ./scan-repo.sh                      # the current folder
#   ./scan-repo.sh ../my-app --only secrets,docker
#   ./scan-repo.sh --severity CRITICAL  # only fail on critical findings
#
# Uses the tools you have installed, and their official Docker images when you
# do not. Get the tools with install-devsecops-tools.sh.
# Exit code: 0 clean, 1 findings, 2 a check could not run.
# shellcheck disable=SC2329 # the scan functions are called through check()
set -uo pipefail

DIR=. ONLY=secrets,deps,docker,shell SEVERITY=HIGH,CRITICAL
NAMES=() RESULTS=()

usage() {
  cat <<'EOF'
Usage: scan-repo.sh [folder] [options]

  --only LIST       Checks to run (default: secrets,deps,docker,shell)
                      secrets  keys and passwords, also in git history (gitleaks)
                      deps     vulnerable packages, risky config (trivy)
                      docker   Dockerfile mistakes (hadolint)
                      shell    shell script bugs (shellcheck)
  --severity LIST   Severities that fail the deps check (default: HIGH,CRITICAL)
  -h, --help        Show this help
EOF
}

die() { printf '[ERROR] %s\n' "$*" >&2; exit 2; }
wants() { [[ ",$ONLY," == *",$1,"* ]]; }

# run_tool NAME IMAGE ARGS... - local program first, Docker image second.
# The folder is mounted read-only at the same path, so output paths match.
run_tool() {
  local name=$1 image=$2
  shift 2
  if command -v "$name" >/dev/null; then
    "$name" "$@"
  elif command -v docker >/dev/null && docker info >/dev/null 2>&1; then
    docker run --rm -v "$DIR:$DIR:ro" -w "$DIR" -v scan-repo-cache:/root/.cache --entrypoint "$name" "$image" "$@"
  else
    echo "$name is not installed, and Docker is not available." >&2
    return 127
  fi
}

# check NAME COMMAND... - exit 1 means findings, anything else means it broke.
check() {
  local name=$1 code
  shift
  printf '\n== %s\n' "$name"
  "$@"
  code=$?
  NAMES+=("$name")
  case $code in
    0) RESULTS+=(clean) ;;
    1) RESULTS+=(findings) ;;
    *) RESULTS+=("could not run") ;;
  esac
}

# Files that git would track, or all files outside git.
files() {
  if git -C "$DIR" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    git -C "$DIR" ls-files -z --cached --others --exclude-standard
  else
    (cd "$DIR" && find . \( -name node_modules -o -name vendor -o -name .git \) -prune -o -type f -print0)
  fi
}

# gitleaks and trivy exit with 1 for their own errors too, such as a failed
# database download. So they are told to use 3 for findings.
found_or_broken() {
  case $1 in
    0) return 0 ;;
    3) return 1 ;;
    *) return 2 ;;
  esac
}

scan_secrets() {
  local mode=dir
  if [[ -e $DIR/.git ]]; then mode=git; fi
  run_tool gitleaks ghcr.io/gitleaks/gitleaks:v8.30.1 "$mode" --exit-code 3 --redact --no-banner --verbose "$DIR"
  found_or_broken $?
}

scan_deps() {
  run_tool trivy ghcr.io/aquasecurity/trivy:0.77.0 fs --quiet --scanners vuln,misconfig \
    --severity "$SEVERITY" --exit-code 3 --skip-dirs node_modules "$DIR"
  found_or_broken $?
}

scan_docker() {
  local list=() f
  while IFS= read -r -d '' f; do
    case ${f##*/} in
      Dockerfile | Dockerfile.* | *.Dockerfile | Containerfile) [[ -f $DIR/$f ]] && list+=("$DIR/$f") ;;
    esac
  done < <(files)
  if [[ ${#list[@]} == 0 ]]; then echo "No Dockerfile here."; return 0; fi
  run_tool hadolint ghcr.io/hadolint/hadolint:v2.14.0-alpine "${list[@]}" && echo "${#list[@]} Dockerfile(s) checked."
}

scan_shell() {
  local list=() f first
  while IFS= read -r -d '' f; do
    [[ -f $DIR/$f ]] || continue
    if [[ $f == *.sh || $f == *.bash ]]; then
      list+=("$DIR/$f")
    elif [[ ${f##*/} != *.* ]]; then
      first=
      IFS= read -r -n 60 first <"$DIR/$f" 2>/dev/null || true
      if [[ $first =~ ^#!.*[/\ ](ba|da|k)?sh([[:space:]]|$) ]]; then list+=("$DIR/$f"); fi
    fi
  done < <(files) 2>/dev/null
  if [[ ${#list[@]} == 0 ]]; then echo "No shell scripts here."; return 0; fi
  run_tool shellcheck koalaman/shellcheck:v0.11.0 --severity=warning "${list[@]}" && echo "${#list[@]} script(s) checked."
}

main() {
  while [[ $# -gt 0 ]]; do
    case $1 in
      --only) [[ $# -ge 2 ]] || die "--only needs a list"; ONLY=$2; shift ;;
      --severity) [[ $# -ge 2 ]] || die "--severity needs a list"; SEVERITY=${2^^}; shift ;;
      -h | --help) usage; exit 0 ;;
      -*) die "Unknown option: $1 (try --help)" ;;
      *) DIR=$1 ;;
    esac
    shift
  done
  [[ -d $DIR ]] || die "No such folder: $DIR"
  DIR=$(cd "$DIR" && pwd)
  local part
  for part in ${ONLY//,/ }; do
    case $part in secrets | deps | docker | shell) ;; *) die "Unknown check: $part" ;; esac
  done

  echo "Scanning $DIR"
  if wants secrets; then check "Secrets" scan_secrets; fi
  if wants deps; then check "Dependencies and config" scan_deps; fi
  if wants docker; then check "Dockerfiles" scan_docker; fi
  if wants shell; then check "Shell scripts" scan_shell; fi

  local i exit_code=0
  printf '\nSummary\n'
  for i in "${!NAMES[@]}"; do
    printf '  %-26s %s\n' "${NAMES[$i]}" "${RESULTS[$i]}"
    case ${RESULTS[$i]} in
      findings) [[ $exit_code == 2 ]] || exit_code=1 ;;
      'could not run') exit_code=2 ;;
    esac
  done
  exit "$exit_code"
}

main "$@"
