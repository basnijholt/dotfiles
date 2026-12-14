# aliases.sh - meant to be sourced in .bash_profile/.zshrc

if [[ $- == *i* ]]; then
    alias cdw="cd ~/Work/ "
    alias cdc="cd ~/Code/ "
    alias mm="micromamba"
    alias p="pytest"
    alias py="python"
    alias pc="prek run --all-files"
    alias nv="nvim"
    alias ccat='command cat'
    alias last_conda_repodata_update='curl -sI https://conda.anaconda.org/conda-forge/linux-64/repodata.json | grep "last-modified"'  # Also see https://anaconda.statuspage.io/ and https://github.com/conda/infrastructure/issues/892
    alias gs='git status'  # I use `gst` from `oh-my-zsh` git plugin but this is a frequent typo
    fixssh() {
        export SSH_AUTH_SOCK="$(ssh-agent-sock)"
        ssh-add -l
    }
    alias gdom='git diff origin/main'
    alias grhom='git reset --hard origin/main'
    alias grsom='git reset --soft origin/main'
    alias gsign='git -c gpg.format=ssh -c "user.signingkey=key::$(ssh-add -L | head -n1)" commit -S --amend --no-edit'
    alias gcai="${HOME}/dotfiles/scripts/commit.py --edit "
    alias gcaia="${HOME}/dotfiles/scripts/commit.py --edit --all "
    alias c='code'
    alias cl='claude --dangerously-skip-permissions '
    alias vcl='CLAUDE_CODE_USE_VERTEX=1 CLOUD_ML_REGION=global ANTHROPIC_MODEL="claude-opus-5-5" ANTHROPIC_DEFAULT_HAIKU_MODEL="claude-haiku-5-5" claude --dangerously-skip-permissions '
    alias cr='coder --dangerously-bypass-approvals-and-sandbox '
    alias cx='codex --dangerously-bypass-approvals-and-sandbox '
    alias oc='opencode '
    alias ge='gemini --yolo --model gemini-3-pro-preview'
    ze() {
        # If a zellij server exists whose socket is gone (e.g. after a mosh
        # drop), `attach --create` would silently fork a second session.
        local name=$(hostname)
        local n=$(pgrep -f "zellij --server .*/${name}\$" | wc -l)
        local live=$(zellij list-sessions -n 2>/dev/null | grep "^${name} " | grep -vc EXITED)
        if (( n > live )); then
            echo "$n zellij servers named '$name' but only $live reachable — kill the orphan (usually the oldest) first:" >&2
            pgrep -fl "zellij --server .*/${name}\$" >&2
            return 1
        fi
        zellij attach --create "$name"
    }
    alias killagent="pkill -9 -f '[a]gent-cli'"
    alias y='yazi '

    _nix_flake_update() {
        local token=""
        if [[ ${NIX_CONFIG:-} != *github.com=* ]]; then
            token="$(gh auth token --hostname github.com 2>/dev/null || true)"
        fi
        if [[ -n "$token" ]]; then
            NIX_CONFIG=${NIX_CONFIG:+"$NIX_CONFIG"$'\n'}"extra-access-tokens = github.com=$token" nix flake update "$@"
        else
            nix flake update "$@"
        fi
    }

    if [[ `uname` == 'Darwin' ]]; then
        alias j='jupyter notebook'
        alias ci='code-insiders'
        alias s='/usr/local/bin/subl'
        alias ss='open -b com.apple.ScreenSaver.Engine'
        alias switch-agent-cli-ip="${HOME}/dotfiles/scripts/switch-agent-cli-ip.py"
        alias tun='autossh -N -M 0 -o "ServerAliveInterval 30" -o "ServerAliveCountMax 3" -L 8888:localhost:9999 cw'
        nosleep() {
            sudo pmset -a disablesleep 1
        }
        sleepok() {
            sudo pmset -a disablesleep 0
        }
        # Relies on having installed x86 brew like:
        # arch -x86_64 /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/master/install.sh)"
        alias x86brew="arch -x86_64 /usr/local/bin/brew"
        alias brew="/opt/homebrew/bin/brew"  # M1 version, to avoid from using x86 version accidentally
    fi
    if [[ `uname` == 'Linux' ]]; then
        alias pbcopy='wl-copy'  # Just because of muscle memory...

        alias nixcacheupdate="~/dotfiles/configs/nixos/scripts/upgrade-from-cache.sh"
    fi

    _nix_rebuild() {
        local action=$1 configs="$HOME/dotfiles/configs" private="$HOME/dotfiles-secrets"
        local rebuild dir flake target=""
        local args=() update_args=()
        shift
        case "$(uname)" in
            Darwin)
                rebuild=darwin-rebuild
                dir="$configs/nix-darwin"
                update_args=(--extra-experimental-features nix-command --extra-experimental-features flakes)
                ;;
            Linux)
                rebuild=nixos-rebuild
                dir="$configs/nixos"
                target="#$(hostname)" || return 1
                if systemctl is-enabled comin.service &>/dev/null; then
                    echo "note: the next Comin deploy supersedes this local switch" >&2
                fi
                if [[ ${1:-} =~ ^[0-9]+$ ]]; then
                    args=(--option max-jobs "$1" --option cores "$1")
                    shift
                fi
                if [[ ${1:-} == --no-local ]]; then
                    args+=(--option substituters "https://cache.nixos.org/ https://nix-community.cachix.org https://cache.nixos-cuda.org https://nixos-raspberrypi.cachix.org")
                fi
                ;;
            *) return 1 ;;
        esac

        flake=$dir
        # The SSH link also covers machines migrated before the marker existed.
        if [[ -e /etc/private-nix-deployment || -L /etc/private-nix-deployment ||
              $(readlink "$HOME/.ssh/id_ed25519" 2>/dev/null) == /run/agenix/ssh-id_ed25519 ]]; then
            if [[ ! -e "$private/.git" || ! -f "$private/flake.nix" || ! -e "$HOME/dotfiles/.git" ||
                  ! -f "$configs/nixos/flake.nix" || ! -f "$configs/nix-darwin/flake.nix" ]]; then
                echo "Private deployment requires both local dotfiles flakes and a separate Git checkout at $private." >&2
                return 1
            fi
            flake=$private
            args+=(--no-write-lock-file --override-input nixos "$configs/nixos" --override-input darwin "$configs/nix-darwin")
        elif [[ $rebuild == darwin-rebuild && ! -d $dir ]]; then
            # The sanitized public branch omits nix-darwin.
            flake="github:basnijholt/dotfiles?dir=configs/nix-darwin"
            args=(--refresh)
        fi
        if [[ $action == update ]]; then
            (cd "$dir" && _nix_flake_update "${update_args[@]}") || return 1
        fi
        sudo "$rebuild" switch "${args[@]}" --flake "$flake$target"
    }

    # Drop the old Darwin alias when re-sourcing this file.
    unalias nixupdate 2>/dev/null || true
    nixswitch() { _nix_rebuild switch "$@"; }
    function nixupdate() { _nix_rebuild update "$@"; }

    zyolo() {
        export ANTHROPIC_BASE_URL=https://api.z.ai/api/anthropic
        export ANTHROPIC_AUTH_TOKEN="$Z_API_KEY"
        claude --dangerously-skip-permissions "$@"
    }

    # Print to HP LaserJet M110we via hp print server
    hpprint() {
        if [[ -z "$1" ]]; then
            echo "Usage: hpprint <file> [copies]"
            echo "       echo 'text' | hpprint -"
            return 1
        fi
        local copies="${2:-1}"
        if [[ "$1" == "-" ]]; then
            lp -h hp.local:631 -d HP_LaserJet_M110we -n "$copies"
        else
            lp -h hp.local:631 -d HP_LaserJet_M110we -n "$copies" "$1"
        fi
    }

    wake() {
        local -A macs=(
            [nuc]="1C:69:7A:0C:B6:37"
            [hp]="C8:D9:D2:0C:E0:34"
            [truenas]="A8:B8:E0:04:49:DE"
            [pc]="24:4B:FE:48:60:2A"
        )
        local host="$1"
        if [[ -z "$host" ]]; then
            echo "Usage: wake <host>"
            echo "Available hosts: ${(k)macs}"
            return 1
        fi
        local mac="${macs[$host]}"
        if [[ -z "$mac" ]]; then
            echo "Unknown host: $host"
            echo "Available hosts: ${(k)macs}"
            return 1
        fi
        wakeonlan "$mac"
    }
fi
