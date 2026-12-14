#!/usr/bin/env bash
# Optional user files, independent of system rebuilds. Never adopt an old checkout.
set -euo pipefail
[[ ${DOTFILES_SKIP_SECRETS:-} != 1 ]] || exit 0
umask 077
root=${DOTFILES_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}
# Never operate on the legacy git-secret checkout inside dotfiles.
dir=${root%/}-secrets
url=${SECRETS_REPO_URL:-git@github.com:basnijholt/dotfiles-secrets.git}
die() { echo "sync-secrets: $*" >&2; exit 1; }
[[ $# == 0 || ( $# == 1 && $1 == --init ) ]] || die 'usage: sync-secrets.sh [--init]'
if [[ ${1:-} == --init ]]; then
  [[ ! -e $dir && ! -L $dir ]] || die "refusing to replace $dir; if enrolled, run without --init; otherwise move it aside and retry --init"
  git clone --branch main --single-branch -- "$url" "$dir"
fi
if [[ ! -d $dir/.git || -L $dir || -L $dir/.git ]]; then
  [[ ${1:-} != --init ]] || die "not a standalone checkout: $dir"
  exit 0
fi
cd "$dir"
if [[ ${1:-} != --init ]]; then
  enabled=$(git config --local --get dotfiles.syncSecrets) || {
    [[ $? == 1 ]] && exit 0
    die 'cannot read enrollment'
  }
  [[ $enabled == true ]] || exit 0
fi
check_checkout() {
  [[ $(git remote get-url origin) == "$url" ]] || die 'unexpected origin'
  [[ $(git branch --show-current) == main ]] || die 'not on main'
  status=$(git status --porcelain --untracked-files=normal)
  [[ -z $status ]] || die 'commit or stash local changes first'
}

[[ $EUID != 0 ]] || die 'run as your normal user, not root'
check_checkout
if [[ ${1:-} != --init ]]; then
  git fetch --no-tags origin refs/heads/main
  tip=$(git rev-parse --verify 'FETCH_HEAD^{commit}')
  git merge-base --is-ancestor HEAD "$tip" || die 'not a fast-forward; push or reconcile local changes first'
  git merge --ff-only --no-overwrite-ignore --no-stat "$tip"
  check_checkout
  [[ $(git rev-parse HEAD) == "$tip" ]] || die 'checkout changed during update'
fi

[[ -f secrets.toml && ! -L secrets.toml ]] || die 'expected a regular secrets.toml'
git ls-files --error-unmatch -- secrets.toml >/dev/null
if [[ ${1:-} == --init ]]; then
  git config --local dotfiles.syncSecrets true
fi
# After the update, require exactly one opt-in, not just the last value.
git config --local --null --get-all dotfiles.syncSecrets | cmp -s - <(printf 'true\0') ||
  die 'expected a single local dotfiles.syncSecrets=true'
exec "$HOME/.local/bin/agesecrets" install --repo "$PWD" --rules secrets.toml --sudo
