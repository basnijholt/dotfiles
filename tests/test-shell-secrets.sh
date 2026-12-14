#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
sed -n '/^# -- Non-public parts$/,/^# -- LM Studio/p' configs/shell/30_misc.sh > "$root/loader.sh"

for shell in bash zsh; do
    bin=$(command -v "$shell")
    home="$root/$shell home"
    mkdir -p "$home/dotfiles-secrets/configs/shell" "$home/dotfiles/secrets/configs/shell"
    echo 'echo legacy' > "$home/dotfiles/secrets/configs/shell/main.sh"
    [[ -z $(env -i HOME="$home" "$bin" -f "$root/loader.sh" 2>&1) ]]
    echo 'echo loaded' > "$home/dotfiles-secrets/configs/shell/main.sh"
    [[ $(env -i HOME="$home" "$bin" -f "$root/loader.sh" 2>&1) == loaded ]]
done
