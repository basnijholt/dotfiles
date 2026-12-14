#!/usr/bin/env bash
# Run from the repository root with public inputs available (or cached).
set -euo pipefail
unset SSH_AUTH_SOCK
export GIT_SSH_COMMAND=false GIT_TERMINAL_PROMPT=0
for dir in configs/nixos configs/nix-darwin; do
    if grep -Eq 'dotfiles-secrets|ssh://|git@github.com:' "$dir"/flake.{nix,lock}; then
        echo "Unexpected private or SSH dependency in $dir" >&2
        exit 1
    fi
done
for host in pc nuc pi4 docker-lxc; do
    nix eval --no-eval-cache --no-update-lock-file "./configs/nixos#nixosConfigurations.$host.config.system.build.toplevel.drvPath"
done
for mac in basnijholt-macbook-pro-{m5,m5-headless,m5-2,m2} basnijholt-macbook-air-m1 marcellas-macbook-air; do
    nix eval --no-eval-cache --no-update-lock-file "./configs/nix-darwin#darwinConfigurations.$mac.system.drvPath"
done
