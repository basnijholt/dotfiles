#!/usr/bin/env bash

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd) || exit 1
bash_bin=$(command -v bash) || exit 1
test_root=$(mktemp -d "${TMPDIR:-/tmp}/nixupdate-test.XXXXXX") || exit 1
trap 'rm -rf "$test_root"' EXIT

mkdir -p "$test_root"/{bin,gh,home/dotfiles/configs/{nixos,nix-darwin}} || exit 1
{
  printf '#!%s\n' "$bash_bin"
  cat <<'MOCK'
case "${0##*/}" in
  uname) printf '%s\n' "$TEST_OS" ;;
  hostname) printf '%s\n' test-host ;;
  gh)
    printf '%s\n' "$*" >>"$TEST_ROOT/gh.log"
    if [[ ${GH_FAIL:-} == 1 ]]; then
      printf 'not logged in\n' >&2
      exit 1
    fi
    printf '%s\n' "${GH_TOKEN:-${GITHUB_TOKEN:-test-token}}"
    ;;
  nix|sudo)
    printf '%s\n' "${0##*/} $*" "${NIX_CONFIG-<unset>}" >>"$TEST_ROOT/commands.log"
    ;;
esac
MOCK
} >"$test_root/mock" || exit 1
chmod +x "$test_root/mock" || exit 1
for cmd in uname hostname nix sudo; do
  ln -s "$test_root/mock" "$test_root/bin/$cmd" || exit 1
done
ln -s "$test_root/mock" "$test_root/gh/gh" || exit 1

cat >"$test_root/check.sh" <<'CHECK' || exit 1
unset NIX_CONFIG GH_FAIL BASH_ENV GH_HOST GH_TOKEN GITHUB_TOKEN
# Set PATH after startup so system shell configuration cannot override it.
export PATH="$TEST_ROOT/bin:$TEST_ROOT/gh"
if [[ "$TEST_OS" == Darwin ]]; then
  # Simulate reloading after the previous macOS alias was installed.
  alias nixupdate='echo old'
fi
source "$ALIASES"

assert_equal() {
  if [[ "$1" != "$2" ]]; then
    printf 'Expected:\n%s\nGot:\n%s\n' "$1" "$2" >&2
    exit 1
  fi
}

command_log="$TEST_ROOT/commands.log"
gh_log="$TEST_ROOT/gh.log"
gh_args='auth token --hostname github.com'
token_line='extra-access-tokens = github.com=test-token'
check_update() {
  : >"$command_log"
  : >"$gh_log"
  _nix_with_github_token nix flake update
  assert_equal "nix flake update"$'\n'"$1" "$(<"$command_log")"
  assert_equal "$2" "$(<"$gh_log")"
}

check_update "$token_line" "$gh_args"
assert_equal '' "${NIX_CONFIG+x}"

GH_HOST=tenant.ghe.com GH_TOKEN=tenant-secret GITHUB_TOKEN=tenant-fallback \
  check_update "$token_line" "$gh_args"
GH_HOST=github.com GH_TOKEN=public-token \
  check_update 'extra-access-tokens = github.com=public-token' "$gh_args"

existing=$'experimental-features = flakes\nmax-jobs = 2'
export NIX_CONFIG="$existing"
check_update "$existing"$'\n'"$token_line" "$gh_args"
assert_equal "$existing" "$NIX_CONFIG"

export NIX_CONFIG="$existing"$'\nextra-access-tokens = github.com=already-configured'
check_update "$NIX_CONFIG" ''

export NIX_CONFIG="$existing"
GH_FAIL=1 check_update "$existing" "$gh_args"
PATH="$TEST_ROOT/bin" check_update "$existing" ''

unset NIX_CONFIG
: >"$command_log"
: >"$gh_log"
start_dir=$PWD
nixupdate >/dev/null
assert_equal "$start_dir" "$PWD"
assert_equal '' "${NIX_CONFIG+x}"
assert_equal "$gh_args" "$(<"$gh_log")"
if [[ "$TEST_OS" == Linux ]]; then
  update='nix flake update'
  rebuild='sudo nixos-rebuild switch --flake .#test-host'
else
  update='nix flake update --extra-experimental-features nix-command --extra-experimental-features flakes'
  rebuild="sudo darwin-rebuild switch --flake $HOME/dotfiles/configs/nix-darwin"
fi
assert_equal "$update"$'\n'"$token_line"$'\n'"$rebuild"$'\n<unset>' "$(<"$command_log")"
CHECK

run_shell() {
  local os
  for os in Linux Darwin; do
    if ! HOME="$test_root/home" TEST_ROOT="$test_root" TEST_OS="$os" \
      ALIASES="$repo_root/configs/shell/10_aliases.sh" \
      "$@" "$test_root/check.sh" >"$test_root/output" 2>&1; then
      printf '%s (%s) failed\n' "$1" "$os" >&2
      cat "$test_root/output" >&2
      return 1
    fi
  done
}

run_shell "$bash_bin" --noprofile --norc -ie || exit 1
if zsh_bin=$(command -v zsh); then
  run_shell "$zsh_bin" -fie || exit 1
else
  printf 'zsh not installed; skipping zsh tests\n'
fi

printf 'nixupdate GitHub token tests passed\n'
