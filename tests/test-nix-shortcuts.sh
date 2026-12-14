#!/usr/bin/env bash
# Exercise the interactive definitions without invoking sudo, gh, or a rebuild.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp/home" LOG="$tmp/log"
mkdir -p "$HOME/.ssh" "$HOME/dotfiles/.git" "$HOME/dotfiles/configs/"{nixos,nix-darwin}
touch "$HOME/dotfiles/configs/"{nixos,nix-darwin}/flake.nix
sed "s|/etc/private-nix-deployment|$tmp/marker|g" configs/shell/10_aliases.sh >"$HOME/aliases"
sed "s|/etc/private-nix-deployment|$tmp/marker|g" configs/nixos/scripts/nix/upgrade-from-cache.sh >"$HOME/cache"
check_cache_guard() {
    # No network: even attempting the initial SSH fetch is a failure.
    if bash -c 'ssh() { echo fetch >>"$LOG"; return 1; }; source "$HOME/cache"' >"$tmp/error" 2>&1; then exit 1; fi
    grep -Fq 'private deployment' "$tmp/error"
    [[ ! -s $LOG ]]
}
cat >"$HOME/check" <<'CHECK'
uname() { echo "$OS"; }
hostname() { echo testhost; }
systemctl() { return 1; }
sudo() { printf '<%s>' "$@" >>"$LOG"; }
source "$HOME/aliases"
_nix_flake_update() { printf 'update:%s\n' "$PWD" >>"$LOG"; return "${UPDATE_RESULT:-0}"; }
source "$HOME/action"
CHECK
run() {
    : >"$LOG"
    echo "$1" >"$HOME/action"
    "${shell[@]}" -i "$HOME/check" </dev/null 2>"$tmp/stderr"
}
refuse() {
    if run "$1" || [[ -s "$LOG" ]]; then echo "Unexpected action: $OS $1: $(cat "$LOG")" >&2; exit 1; fi
}
for sh in bash zsh; do
    if [[ $sh == bash ]]; then shell=(bash --noprofile --norc); else shell=(zsh -f); fi
    for OS in Darwin Linux; do
        export OS
        if [[ $OS == Darwin ]]; then dir=nix-darwin; suffix=; else dir=nixos; suffix='#testhost'; fi
        run nixswitch
        grep -Fq "<--flake><$HOME/dotfiles/configs/$dir$suffix>" "$LOG"
        run nixupdate
        grep -Fq "update:$HOME/dotfiles/configs/$dir" "$LOG"
        touch "$tmp/marker"
        refuse nixswitch
        refuse nixupdate
        check_cache_guard
        mkdir -p "$HOME/dotfiles-secrets/.git"
        touch "$HOME/dotfiles-secrets/flake.nix"
        for cmd in nixswitch nixupdate; do
            run "$cmd"
            grep -Fq "<--flake><$HOME/dotfiles-secrets$suffix>" "$LOG"
            for input in nixos darwin; do
                subdir=nixos; [[ $input != darwin ]] || subdir=nix-darwin
                grep -Fq "<--override-input><$input><$HOME/dotfiles/configs/$subdir>" "$LOG"
            done
            grep -Fq '<--no-write-lock-file>' "$LOG"
            ! grep -Fq '<>' "$LOG" || exit 1
        done
        if UPDATE_RESULT=1 run nixupdate || grep -q rebuild "$LOG"; then exit 1; fi
        if [[ $OS == Linux ]]; then
            run 'nixswitch 3 --no-local'
            grep -Fq '<--option><max-jobs><3><--option><cores><3><--option><substituters>' "$LOG"
        fi
        mv "$HOME/dotfiles/configs/nix-darwin" "$tmp/mac"
        refuse nixswitch
        mv "$tmp/mac" "$HOME/dotfiles/configs/nix-darwin"
        rm "$tmp/marker"
        rm -r "$HOME/dotfiles-secrets"
        ln -s /run/agenix/ssh-id_ed25519 "$HOME/.ssh/id_ed25519"
        refuse nixswitch
        check_cache_guard
        rm "$HOME/.ssh/id_ed25519"
        if [[ $OS == Darwin ]]; then
            mv "$HOME/dotfiles/configs/nix-darwin" "$tmp/mac"
            run nixswitch
            grep -Fq '<--refresh><--flake><github:basnijholt/dotfiles?dir=configs/nix-darwin>' "$LOG"
            mv "$tmp/mac" "$HOME/dotfiles/configs/nix-darwin"
        fi
        echo "$sh $OS OK"
    done
done
