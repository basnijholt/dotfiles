#!/usr/bin/env bash
set -euo pipefail
script=$(cd "$(dirname "$0")/.." && pwd)/scripts/sync-secrets.sh
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_ALLOW_PROTOCOL=file
export DOTFILES_ROOT="$root/home with spaces" SECRETS_REPO_URL="$root/origin" MARKER="$root/ran"
export HOME="$root/home"
mkdir -p "$HOME/.local/bin"
cat > "$HOME/.local/bin/agesecrets" <<'CLI'
#!/usr/bin/env bash
set -euo pipefail
[[ $PWD == "$DOTFILES_ROOT-secrets" && $(umask) == 0077 ]]
[[ $# == 6 && $1 == install && $2 == --repo && $3 == "$PWD" ]]
[[ $4 == --rules && $5 == secrets.toml && $6 == --sudo ]]
cat version > "$MARKER"
CLI
chmod +x "$HOME/.local/bin/agesecrets"
export GIT_AUTHOR_NAME=fixture GIT_AUTHOR_EMAIL=test@example.invalid
export GIT_COMMITTER_NAME=$GIT_AUTHOR_NAME GIT_COMMITTER_EMAIL=$GIT_AUTHOR_EMAIL
checkout=$DOTFILES_ROOT-secrets
mkdir -p "$DOTFILES_ROOT"
run() { bash "$script" "$@"; }
refuse() {
  : > "$MARKER"
  if run "$@"; then echo 'unexpected sync success' >&2; exit 1; fi
  [[ ! -s $MARKER ]]
}
# Even on a formerly allowlisted hostname a public install must stay offline.
export SYNC_SECRETS_HOSTNAME=pc
run
[[ ! -e $checkout ]]
git init -q -b main "$SECRETS_REPO_URL"
seed() { git -C "$SECRETS_REPO_URL" "$@"; }
cat > "$SECRETS_REPO_URL/install" <<'INSTALL'
#!/usr/bin/env bash
set -eu
echo legacy > "$MARKER"
INSTALL
chmod +x "$SECRETS_REPO_URL/install"
echo 1 > "$SECRETS_REPO_URL/version"
seed add .; seed commit -qm 'legacy executable'
refuse --init
refuse --init >"$root/retry" 2>&1
grep -q "move it aside" "$root/retry"
mv "$checkout" "$root/legacy"
echo '[files]' > "$SECRETS_REPO_URL/secrets.toml"
seed add .; seed commit -qm 'add TOML rules'
git clone -q "$SECRETS_REPO_URL" "$root/old"
ln -s "$root/old" "$checkout"
run
refuse --init
unlink "$checkout"
mv "$root/old" "$checkout"
old=$(git -C "$checkout" rev-parse HEAD)
echo 2 > "$SECRETS_REPO_URL/version"; seed commit -qam 'second installer'
run
[[ ! -s $MARKER && $(git -C "$checkout" rev-parse HEAD) = "$old" ]]
refuse --init
legacy=$DOTFILES_ROOT/secrets
mv "$checkout" "$legacy"
run --init
[[ $(cat "$MARKER") = 2 ]]
[[ $(git -C "$legacy" rev-parse HEAD) = "$old" ]]
[[ -d $checkout/.git && ! -e $legacy/.git/ORIG_HEAD ]]
refuse --init
run
[[ $(cat "$MARKER") = 2 ]]
echo 3 > "$SECRETS_REPO_URL/version"; seed commit -qam 'update'
# Even an enrolled checkout must not fetch or install during system activation.
: > "$MARKER"
DOTFILES_SKIP_SECRETS=1 run
git -C "$checkout" config --local dotfiles.syncSecrets false
run
git -C "$checkout" config --local dotfiles.syncSecrets true
[[ ! -s $MARKER && $(cat "$checkout/version") = 2 ]]
[[ $(git -C "$checkout" rev-parse origin/main) = "$(git -C "$checkout" rev-parse HEAD)" ]]
run
[[ $(cat "$MARKER") = 3 ]]
localgit() { git -C "$checkout" "$@"; }
localgit config --add dotfiles.syncSecrets true
refuse
localgit config --replace-all dotfiles.syncSecrets $'true\n'
refuse
localgit config --replace-all dotfiles.syncSecrets true
localgit config status.showUntrackedFiles no
touch "$checkout/extra"; refuse; unlink "$checkout/extra"
mkdir -p "$checkout/.git/hooks"
printf '%s\n' '#!/bin/sh' 'echo dirty >> version' > "$checkout/.git/hooks/post-merge"
chmod +x "$checkout/.git/hooks/post-merge"
echo 4 > "$SECRETS_REPO_URL/version"; seed commit -qam 'local edit during update'
refuse; localgit restore version
printf '%s\n' '#!/bin/sh' 'git config --unset dotfiles.syncSecrets' > "$checkout/.git/hooks/post-merge"
echo 5 > "$SECRETS_REPO_URL/version"; seed commit -qam 'opt out during update'
refuse; localgit config dotfiles.syncSecrets true; unlink "$checkout/.git/hooks/post-merge"
localgit remote set-url origin "$legacy"; refuse
localgit remote set-url origin "$SECRETS_REPO_URL"
localgit switch -qc work; refuse; localgit switch -q main
echo dirty >> "$checkout/version"; refuse
localgit commit -qam ahead; refuse
localgit switch -qc keep; localgit branch -f main origin/main; localgit switch -q main
seed rm -q install; seed commit -qm 'remove obsolete installer'
run
[[ $(cat "$MARKER") = 5 ]]
seed rm -q secrets.toml; seed commit -qm 'no rules'; refuse
ln -s version "$SECRETS_REPO_URL/secrets.toml"
seed add secrets.toml; seed commit -qm 'redirected rules'; refuse
seed restore --source=HEAD~2 --staged --worktree secrets.toml; seed commit -qm 'restore rules'
run
[[ $(cat "$MARKER") = 5 ]]
echo local-only >> "$checkout/.git/info/exclude"
echo mine > "$checkout/local-only"
echo upstream > "$SECRETS_REPO_URL/local-only"; seed add local-only; seed commit -qm 'track ignored path'
refuse
[[ $(cat "$checkout/local-only") = mine ]]
mv "$checkout" "$root/enrolled"; mkdir "$checkout"
run
printf 'sync-secrets tests passed\n'
