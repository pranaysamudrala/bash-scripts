#!/usr/bin/env bash
# install-git-hooks.sh - stop secrets from being committed.
#
#   ./install-git-hooks.sh              # this repository
#   ./install-git-hooks.sh --global     # every repository of this user
#   ./install-git-hooks.sh --uninstall
#
# Adds a pre-commit hook that checks the staged changes with gitleaks, or with
# built-in patterns when gitleaks is missing. An existing hook is kept and still
# runs. To commit anyway after a false alarm: git commit --no-verify
set -euo pipefail

MARK='# installed by install-git-hooks.sh'
info() { printf '[INFO] %s\n' "$*"; }
die() { printf '[ERROR] %s\n' "$*" >&2; exit 1; }

hook() {
  cat <<'HOOK'
#!/usr/bin/env bash
# installed by install-git-hooks.sh
# Blocks commits that contain secrets. Skip once with: git commit --no-verify
set -u
bad=0
say() { printf '%s\n' "$*" >&2; }

# 1. Files that should never be in git.
while IFS= read -r -d '' file; do
  case ${file##*/} in
    .env.example | .env.sample | .env.template) ;;
    .env | .env.* | id_rsa | id_ed25519 | id_ecdsa | *.pfx | *.p12 | *.keystore | credentials.json | *.tfstate)
      say "  $file: this kind of file usually holds secrets"
      bad=1
      ;;
  esac
  size=$(git cat-file -s ":$file" 2>/dev/null || echo 0)
  if [ "$size" -gt 5242880 ]; then
    say "  $file: $((size / 1048576)) MB is too large for git, use Git LFS"
    bad=1
  fi
done < <(git diff --cached --name-only -z --diff-filter=ACMR)

# 2. Secrets in the added lines.
if command -v gitleaks >/dev/null; then
  if ! out=$(gitleaks git --pre-commit --staged --redact --no-banner --verbose 2>&1); then
    say "$out"
    bad=1
  fi
else
  patterns='-----BEGIN ([A-Z]+ )?PRIVATE KEY( BLOCK)?-----'
  patterns+='|(AKIA|ASIA)[A-Z2-7]{16}'
  patterns+='|gh[pousr]_[A-Za-z0-9]{36,}|github_pat_[A-Za-z0-9_]{50,}|glpat-[A-Za-z0-9_-]{20,}'
  patterns+='|xox[baprs]-[A-Za-z0-9-]{10,}|sk_live_[A-Za-z0-9]{20,}|AIza[0-9A-Za-z_-]{35}'
  patterns+="|(password|passwd|secret|api_?key|access_?token)[\"']?[[:space:]]*[:=][[:space:]]*[\"'][^\"'\$<{[:space:]]{8,}[\"']"
  # Print the file and line, never the secret itself.
  found=$(git diff --cached --unified=0 --no-color --diff-filter=ACMR | awk '
    /^\+\+\+ / { file = substr($0, 7); next }
    /^@@ / { split($3, p, ","); line = substr(p[1], 2) - 1; next }
    /^\+/ { line++; print file ":" line ":" substr($0, 2) }' |
    grep -iE -- "$patterns" | cut -d: -f1,2)
  if [ -n "$found" ]; then
    say "  Possible secrets in:"
    say "$found"
    bad=1
  fi
fi

if [ "$bad" != 0 ]; then
  say ""
  say "Commit stopped. Remove the secret, or run: git commit --no-verify"
  exit 1
fi

# 3. The hook that was here before.
previous="$(dirname "$0")/pre-commit.previous"
if [ -x "$previous" ]; then exec "$previous" "$@"; fi

# With a global hook, still run the one of the repository.
own="$(git rev-parse --git-common-dir)/hooks/pre-commit"
if [ -x "$own" ] && [ ! "$own" -ef "$0" ]; then exec "$own" "$@"; fi
exit 0
HOOK
}

main() {
  local global=0 uninstall=0 dir file
  while [[ $# -gt 0 ]]; do
    case $1 in
      --global) global=1 ;;
      --uninstall) uninstall=1 ;;
      -h | --help) sed -n '2,10s/^# \{0,1\}//p' "$0"; exit 0 ;;
      *) die "Unknown option: $1 (try --help)" ;;
    esac
    shift
  done
  command -v git >/dev/null || die "git is not installed."

  if [[ $global == 1 ]]; then
    dir=$(git config --global --type=path core.hooksPath || true)
    dir=${dir:-${XDG_CONFIG_HOME:-$HOME/.config}/git/hooks}
  else
    git rev-parse --git-dir >/dev/null 2>&1 || die "This is not a git repository. Go into one, or use --global."
    dir=$(git rev-parse --git-path hooks)
  fi
  file=$dir/pre-commit

  if [[ $uninstall == 1 ]]; then
    if [[ ! -f $file ]] || ! grep -qF "$MARK" "$file"; then info "Nothing to remove."; exit 0; fi
    rm -f "$file"
    if [[ -f $file.previous ]]; then mv "$file.previous" "$file"; info "Put the earlier hook back."; fi
    if [[ $global == 1 && $(git config --global --type=path core.hooksPath || true) == "$dir" && ! -e $file ]]; then
      git config --global --unset core.hooksPath
    fi
    info "Removed the hook from $dir"
    exit 0
  fi

  mkdir -p "$dir"
  if [[ -e $file ]] && ! grep -qF "$MARK" "$file"; then
    [[ ! -e $file.previous ]] || die "Both $file and $file.previous exist. Move one away first."
    mv "$file" "$file.previous"
    info "Kept your existing hook as $file.previous. It still runs."
  fi
  hook >"$file"
  chmod +x "$file"
  if [[ $global == 1 ]]; then git config --global core.hooksPath "$dir"; fi
  info "Installed $file"
  command -v gitleaks >/dev/null || info "Tip: install gitleaks for better detection (install-devsecops-tools.sh gitleaks)"
}

main "$@"
