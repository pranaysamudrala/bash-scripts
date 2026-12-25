#!/usr/bin/env bash
# install-devsecops-tools.sh - install common DevSecOps command line tools.
#
#   ./install-devsecops-tools.sh                    # the default set
#   ./install-devsecops-tools.sh kubectl helm       # only these
#   ./install-devsecops-tools.sh trivy@0.77.0       # a specific version
#
# Versions are pinned, and every download is checked against a SHA-256 sum
# before it is installed. Nothing is installed when a checksum does not match.
set -euo pipefail

DEFAULT_TOOLS=(kubectl helm trivy gitleaks hadolint shellcheck syft grype cosign yq)

declare -A VERSION=(
  [kubectl]=1.38.0 [helm]=4.3.3 [trivy]=0.77.0 [gitleaks]=8.30.1 [hadolint]=2.14.0
  [shellcheck]=0.11.0 [syft]=1.58.0 [grype]=0.124.0 [cosign]=3.1.7 [yq]=4.55.1 [terraform]=1.17.3
)
declare -A ABOUT=(
  [kubectl]="Kubernetes client" [helm]="Kubernetes package manager"
  [trivy]="Vulnerability and misconfiguration scanner" [gitleaks]="Finds secrets in git"
  [hadolint]="Dockerfile linter" [shellcheck]="Shell script linter" [syft]="Creates SBOMs"
  [grype]="Scans images and SBOMs for vulnerabilities" [cosign]="Signs and verifies images"
  [yq]="jq for YAML" [terraform]="Infrastructure as code (not in the default set)"
)
# ShellCheck publishes no checksum file, so its sums are kept here.
declare -A SHELLCHECK_SHA256=(
  [0.11.0_x86_64]=b7af85e41cc99489dcc21d66c6d5f3685138f06d34651e6d34b42ec6d54fe6f6
  [0.11.0_aarch64]=68a8133197a50beb8803f8d42f9908d1af1c5540d4bb05fdfca8c1fa47decefc
)

DEST=/usr/local/bin
DRY_RUN=0
TMP=""

info() { printf '[INFO] %s\n' "$*"; }
die() { printf '[ERROR] %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<EOF
Usage: install-devsecops-tools.sh [options] [tool[@version] ...]

Options:
  --list        Show the tools and their pinned versions
  --dir DIR     Install into DIR (default: $DEST)
  --dry-run     Show what would be downloaded
  -h, --help    Show this help
EOF
}

list_tools() {
  local t
  for t in $(printf '%s\n' "${!VERSION[@]}" | sort); do
    printf '%-12s %-9s %s\n' "$t" "${VERSION[$t]}" "${ABOUT[$t]}"
  done
}

fetch() { curl -fsSL --retry 3 --connect-timeout 15 -o "$2" "$1"; }

# Print the checksum for FILE from a "sum  file" list, or a bare sum.
sum_from() {
  awk -v f="$2" 'NF == 1 { print $1; exit } { n = $2; sub(/^\*/, "", n); sub(/^.*\//, "", n) } n == f { print $1; exit }' "$1"
}

install_tool() {
  local tool=$1 v=$2 gh=https://github.com base file sums="" sum="" kind=binary inner=$1
  case "$tool" in
    kubectl)
      base=https://dl.k8s.io/release/v$v/bin/linux/$ARCH file=kubectl sums=$base/kubectl.sha256
      ;;
    helm)
      base=https://get.helm.sh file=helm-v$v-linux-$ARCH.tar.gz sums=$base/$file.sha256sum
      kind=tar inner=linux-$ARCH/helm
      ;;
    trivy)
      local a=64bit
      [[ $ARCH == arm64 ]] && a=ARM64
      base=$gh/aquasecurity/trivy/releases/download/v$v file=trivy_${v}_Linux-$a.tar.gz
      sums=$base/trivy_${v}_checksums.txt kind=tar
      ;;
    gitleaks)
      local a=x64
      [[ $ARCH == arm64 ]] && a=arm64
      base=$gh/gitleaks/gitleaks/releases/download/v$v file=gitleaks_${v}_linux_$a.tar.gz
      sums=$base/gitleaks_${v}_checksums.txt kind=tar
      ;;
    hadolint)
      local a=x86_64
      [[ $ARCH == arm64 ]] && a=arm64
      base=$gh/hadolint/hadolint/releases/download/v$v file=hadolint-linux-$a sums=$base/$file.sha256
      ;;
    shellcheck)
      base=$gh/koalaman/shellcheck/releases/download/v$v file=shellcheck-v$v.linux.$UNAME_M.tar.gz
      kind=tar inner=shellcheck-v$v/shellcheck
      sum=${SHELLCHECK_SHA256[${v}_$UNAME_M]:-}
      [[ -n $sum ]] || die "No known checksum for shellcheck $v. Add it to SHELLCHECK_SHA256 in this script."
      ;;
    syft | grype)
      base=$gh/anchore/$tool/releases/download/v$v file=${tool}_${v}_linux_$ARCH.tar.gz
      sums=$base/${tool}_${v}_checksums.txt kind=tar
      ;;
    cosign)
      base=$gh/sigstore/cosign/releases/download/v$v file=cosign-linux-$ARCH sums=$base/cosign_checksums.txt
      ;;
    yq)
      base=$gh/mikefarah/yq/releases/download/v$v file=yq_linux_$ARCH sums=$base/checksums-bsd
      ;;
    terraform)
      base=https://releases.hashicorp.com/terraform/$v file=terraform_${v}_linux_$ARCH.zip
      sums=$base/terraform_${v}_SHA256SUMS kind=zip
      ;;
  esac

  info "$tool $v"
  if [[ $DRY_RUN == 1 ]]; then
    printf '  %s\n  -> %s/%s\n' "$base/$file" "$DEST" "$tool"
    return
  fi

  local work=$TMP/$tool
  mkdir -p "$work"
  if [[ -z $sum ]]; then
    fetch "$sums" "$work/sums" || die "Cannot download the checksums of $tool $v. Does this version exist?"
    if [[ $tool == yq ]]; then # "SHA256 (file) = sum"
      sum=$(awk -v f="($file)" '$1 == "SHA256" && $2 == f { print $4 }' "$work/sums")
    else
      sum=$(sum_from "$work/sums" "$file")
    fi
  fi
  [[ $sum =~ ^[0-9a-f]{64}$ ]] || die "No SHA-256 checksum found for $file"
  fetch "$base/$file" "$work/$file" || die "Cannot download $base/$file"
  echo "$sum  $work/$file" | sha256sum -c --status - || die "Checksum mismatch for $file. Not installed."

  case $kind in
    binary) inner=$file ;;
    tar) tar -xzf "$work/$file" -C "$work" "$inner" ;;
    zip) unzip -qo "$work/$file" "$inner" -d "$work" ;;
  esac
  "${SUDO[@]}" install -m 0755 "$work/$inner" "$DEST/$tool"
}

main() {
  local tools=() t name version
  while [[ $# -gt 0 ]]; do
    case $1 in
      --list) list_tools; exit 0 ;;
      --dir) [[ $# -ge 2 ]] || die "--dir needs a folder"; DEST=$2; shift ;;
      --dry-run) DRY_RUN=1 ;;
      -h | --help) usage; exit 0 ;;
      -*) die "Unknown option: $1 (try --help)" ;;
      *) tools+=("$1") ;;
    esac
    shift
  done
  [[ ${#tools[@]} -gt 0 ]] || tools=("${DEFAULT_TOOLS[@]}")

  # Check every name first, so a typo does not leave half of them installed.
  for t in "${tools[@]}"; do
    [[ -n ${VERSION[${t%%@*}]:-} ]] || die "Unknown tool: ${t%%@*} (see --list)"
    if [[ $t == *@* && ! ${t#*@} =~ ^v?[0-9]+\.[0-9]+\.[0-9]+$ ]]; then die "Bad version: $t (use tool@1.2.3)"; fi
    [[ ${t%%@*} != terraform || $DRY_RUN == 1 ]] || command -v unzip >/dev/null || die "terraform needs unzip. Install it first."
  done

  [[ $(uname -s) == Linux ]] || die "This script is for Linux."
  UNAME_M=$(uname -m)
  case $UNAME_M in
    x86_64) ARCH=amd64 ;;
    aarch64 | arm64) ARCH=arm64 UNAME_M=aarch64 ;;
    *) die "Unsupported CPU: $UNAME_M" ;;
  esac
  for t in curl tar sha256sum; do command -v "$t" >/dev/null || die "$t is needed. Install it first."; done

  SUDO=()
  if [[ $DRY_RUN == 0 ]]; then
    if [[ ! -d $DEST ]]; then mkdir -p "$DEST" 2>/dev/null || SUDO=(sudo); fi
    [[ -w $DEST ]] || SUDO=(sudo)
    "${SUDO[@]}" mkdir -p "$DEST"
  fi
  TMP=$(mktemp -d)
  trap 'rm -rf "$TMP"' EXIT

  for t in "${tools[@]}"; do
    name=${t%%@*}
    version=${VERSION[$name]}
    if [[ $t == *@* ]]; then version=${t#*@}; fi
    install_tool "$name" "${version#v}"
  done
  [[ $DRY_RUN == 1 ]] || info "Installed ${#tools[@]} tool(s) into $DEST"
}

main "$@"
