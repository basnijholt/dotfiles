# misc.sh - meant to be sourced in .bash_profile/.zshrc

# -- Homebrew (before dotbins because eza is not in dotbins on MacOS)
if [ -f "/opt/homebrew/bin/brew" ]; then
   eval "$(/opt/homebrew/bin/brew shellenv)"
fi

# Clear the config override inherited from the retired ZFS daemon setup.
if [ "${ATUIN_CONFIG_DIR:-}" = "$HOME/.config/atuin/zfs" ]; then
  unset ATUIN_CONFIG_DIR
fi

# Prefer NixOS's Atuin so the shell client and its daemon use the same package.
# Dotbins remains the provider on non-NixOS machines.
if [ -x /run/current-system/sw/bin/atuin ]; then
  atuin() {
    /run/current-system/sw/bin/atuin "$@"
  }
fi

# -- Dotbins
[ -n "$ZSH_VERSION" ] && source "$HOME/.dotbins/shell/zsh.sh"
[ -n "$BASH_VERSION" ] && source "$HOME/.dotbins/shell/bash.sh"

# -- Rust
if [ -f "$HOME/.cargo/env" ]; then
    . "$HOME/.cargo/env"
fi

# -- Non-public parts
# Reuse sync-secrets.sh enrollment, but never sync or run an installer at startup.
if [ -d "$HOME/dotfiles-secrets/.git" ] && (
    dir=$HOME/dotfiles-secrets
    file=configs/shell/main.sh
    origin=git@github.com:basnijholt/dotfiles-secrets.git
    for entry in "$dir" "$dir/.git" "$dir/.git/config" "$dir/.git/HEAD" "$dir/.git/index" \
                 "$dir/configs" "$dir/configs/shell" "$dir/$file"; do
        [ ! -L "$entry" ] && [ -O "$entry" ] || exit 1
    done
    [ -f "$dir/$file" ] && [ ! -e "$dir/.git/commondir" ] &&
    [ -f "$dir/.git/config" ] && [ -f "$dir/.git/HEAD" ] && [ -f "$dir/.git/index" ] || exit 1

    # Ignore inherited Git redirects; keep all probes local and read-only.
    repo_git() {
        command env -i PATH="$PATH" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null \
            GIT_ALLOW_PROTOCOL= GIT_NO_LAZY_FETCH=1 GIT_NO_REPLACE_OBJECTS=1 \
            git -C "$dir" -c core.fsmonitor=false -c core.hooksPath=/dev/null "$@"
    }
    [ "$(repo_git config --local --no-includes --get-all dotfiles.syncSecrets)" = true ] &&
    [ "$(repo_git config --local --no-includes --get-all remote.origin.url)" = "$origin" ] &&
    [ "$(repo_git remote get-url --all origin)" = "$origin" ] &&
    [ "$(repo_git rev-parse --show-toplevel)" = "$dir" ] &&
    [ "$(repo_git symbolic-ref -q HEAD)" = refs/heads/main ] || exit 1

    # Match the bytes and regular-file mode against both HEAD and the index.
    # Unlike git status this bypasses clean filters and assume-unchanged.
    mode=100644
    [ ! -x "$dir/$file" ] || mode=100755
    oid=$(repo_git hash-object --no-filters -- "$file") &&
    [ "$(repo_git ls-tree HEAD -- "$file")" = "$mode blob $oid"$'\t'"$file" ] &&
    [ "$(repo_git ls-files --stage -- "$file")" = "$mode $oid 0"$'\t'"$file" ]
) 2>/dev/null; then
    . "$HOME/dotfiles-secrets/configs/shell/main.sh"
fi

# -- LM Studio CLI (lms)
if [ -f "$HOME/.lmstudio/bin/lms" ]; then
    export PATH="$PATH:$HOME/.lmstudio/bin"
fi
