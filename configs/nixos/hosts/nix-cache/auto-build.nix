# Automatic nix build service for caching
{ config, pkgs, ... }:

let
  stateDir = "/var/lib/nix-auto-build";
  rootsDir = "${stateDir}/roots";
  lockFile = "${stateDir}/build-gc.lock";
in
{
  # --- Auto-Build Service ---
  systemd.services.nix-auto-build = {
    description = "Build and cache NixOS configurations";
    # Let an in-flight build finish without blocking a comin switch.
    restartIfChanged = false;
    path = with pkgs; [
      git
      config.nix.package
      openssh
      jq
      uv
      python3
      util-linux
    ];
    script = ''
      set -euo pipefail
      export NIX_REMOTE=daemon
      exec 9>${lockFile}
      flock 9

      DOTFILES="${stateDir}/dotfiles"

      # Clone or update dotfiles
      if [ ! -d "$DOTFILES" ]; then
        git clone https://github.com/basnijholt/dotfiles.git "$DOTFILES"
      else
        cd "$DOTFILES"
        git fetch origin
        git reset --hard origin/main
      fi

      cd "$DOTFILES/configs/nixos"

      # Update flake inputs
      nix flake update

      # Update overrides (e.g. llama-cpp)
      # We assume the script is robust and uses 'uv' for dependencies
      export XDG_CACHE_HOME="${stateDir}/.cache"
      if [ -f "scripts/update_overrides.py" ]; then
        echo "Running update_overrides.py..."
        uv run scripts/update_overrides.py || echo "Warning: Update overrides failed"
      fi

      # Get the commit ID of the nixpkgs input (locked in flake.lock)
      COMMIT_ID=$(jq -r .nodes.nixpkgs.locked.rev flake.lock)

      # Build all host configurations (--cores 1 to limit memory usage)
      for host in pc nuc hp; do
        echo "Building $host..."
        result="${stateDir}/result-$host"
        if nix build .#nixosConfigurations.$host.config.system.build.toplevel \
          --out-link "$result" \
          --print-out-paths \
          --cores 1 \
          --max-jobs 1; then
            # Register an independent root before the next build replaces result-$host.
            nix-store --realise "$result" --add-root "${rootsDir}/$host-$(date -u +%Y%m%d)"
            echo "$COMMIT_ID" > "${stateDir}/$host.rev"
        else
            echo "Warning: $host build failed, continuing..."
        fi
      done

      echo "All builds completed at $(date)"
    '';
    serviceConfig = {
      Type = "oneshot";
      User = "root";
      # Generous timeout for CUDA builds
      TimeoutStartSec = "3d";
    };
  };

  # --- Daily Timer ---
  systemd.timers.nix-auto-build = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 02:00:00";
      Persistent = true;
      RandomizedDelaySec = "1h";
    };
  };

  systemd.services.nix-cache-gc = {
    description = "Expire old build roots and collect the Nix cache store";
    # Let GC finish, or finish waiting for the build lock, during a switch.
    restartIfChanged = false;
    path = [
      pkgs.findutils
      config.nix.package
      pkgs.util-linux
    ];
    environment.NIX_REMOTE = "daemon";
    serviceConfig = {
      Type = "oneshot";
      TimeoutStartSec = "infinity";
    };
    script = ''
      set -euo pipefail
      exec 9>${lockFile}
      flock 9

      # Keep result-* and system profiles; only expire the dated symlinks.
      find ${rootsDir} -mindepth 1 -maxdepth 1 -type l -mmin +43200 -delete
      # Unrooted manually built or copied paths can be collected too.
      nix-store --gc
    '';
  };

  systemd.timers.nix-cache-gc = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "weekly";
      Persistent = true;
    };
  };

  systemd.tmpfiles.rules = [
    "d ${stateDir} 0755 root root -"
    "d ${rootsDir} 0755 root root -"
  ];
}
