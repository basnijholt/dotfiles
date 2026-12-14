#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
root=$(mktemp -d "$PWD/.test-shell.XXXXXXXX")
trap 'rm -rf -- "$root"' EXIT
unset GIT_DIR GIT_COMMON_DIR GIT_WORK_TREE GIT_INDEX_FILE
export HOME="$root/home with spaces" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_ALLOW_PROTOCOL=
export GIT_AUTHOR_NAME=fixture GIT_AUTHOR_EMAIL=test@example.invalid
export GIT_COMMITTER_NAME=$GIT_AUTHOR_NAME GIT_COMMITTER_EMAIL=$GIT_AUTHOR_EMAIL
# Exercise just the loader, never Homebrew, Dotbins or other startup code.
sed -n '/^# -- Non-public parts$/,/^# -- LM Studio/p' configs/shell/30_misc.sh > "$root/loader.sh"
check() {
  local shell output
  for shell in bash zsh; do
    output=$(env -i PATH="$PATH" HOME="$HOME" "${@:3}" "$shell" -f -c '
      . "$1"
      printf "%s" "${fixture:-skipped}"
    ' shell "$root/loader.sh" 2>&1)
    if [[ $output != "$2" ]]; then
      printf '%s: %s: expected %s, got %s\n' "$shell" "$1" "$2" "$output" >&2
      exit 1
    fi
  done
}

dir=$HOME/dotfiles-secrets
file=configs/shell/main.sh
origin=git@github.com:basnijholt/dotfiles-secrets.git
repo() { git -C "$dir" -c core.hooksPath=/dev/null "$@"; }
mkdir -p "$HOME/dotfiles/secrets/configs/shell"
check public skipped
echo fixture=legacy > "$HOME/dotfiles/secrets/$file"
check legacy skipped
mkdir -p "$dir/configs/shell"
echo fixture=loaded > "$dir/$file"
check arbitrary-directory skipped
git init -q -b main "$dir"
repo remote add origin "$origin"
repo add .; repo commit --no-gpg-sign -qm fixture
check unenrolled skipped
repo config dotfiles.syncSecrets true
check enrolled loaded
repo config dotfiles.syncSecrets false
check disabled skipped
repo config dotfiles.syncSecrets true
repo remote set-url origin incorrect
check wrong-origin skipped
repo remote set-url origin "$origin"
repo config url.redirected.insteadOf "$origin"
check rewritten-origin skipped
repo config --unset url.redirected.insteadOf
repo switch -qc other; check wrong-branch skipped; repo switch -q main
repo config core.worktree "$HOME"; check redirected-worktree skipped; repo config --unset core.worktree
mv "$dir" "$root/actual"; ln -s "$root/actual" "$dir"
check symlink-checkout skipped
unlink "$dir"
mkdir -p "$dir/configs/shell"
git init -q -b main "$dir"
cp "$root/actual/$file" "$dir/$file"
check inherited-repository skipped "GIT_DIR=$root/actual/.git" "GIT_WORK_TREE=$dir"
rm -rf "$dir"; mv "$root/actual" "$dir"
for part in .git .git/config .git/HEAD .git/index configs configs/shell "$file"; do
  mv "$dir/$part" "$root/actual"; ln -s "$root/actual" "$dir/$part"
  check "symlink-$part" skipped
  unlink "$dir/$part"; mv "$root/actual" "$dir/$part"
done
repo update-index --assume-unchanged "$file"
echo fixture=edited > "$dir/$file"
check modified skipped
repo update-index --no-assume-unchanged "$file"
repo add "$file"; check staged skipped
repo restore --staged --worktree "$file"
repo rm -q --cached "$file"; check untracked skipped
repo restore --staged "$file"; check restored loaded
echo 'shell secrets tests passed'
