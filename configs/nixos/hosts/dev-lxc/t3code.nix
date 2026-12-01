# T3 Code for coding agents on the NAS's spare cores, proxied via
# t3dev.lab.nijho.lt (Traefik in docker-lxc). Kept out of default.nix
# because docker-lxc imports that file.
{ lib, pkgs, ... }:

{
  local.t3code = {
    enable = true;
    host = "0.0.0.0";
  };
  networking.firewall.allowedTCPPorts = [ 3773 ];

  # Parallel agent test runs (`pytest -n auto` = 1 worker per core, ~300 MB
  # each) overflow the 12 GB container and OOM-kill t3code. Cap `-n auto`.
  environment.sessionVariables.PYTEST_XDIST_AUTO_NUM_WORKERS = "4";

  systemd.services.prune-worktree-deps.serviceConfig = {
    Type = "oneshot";
    User = "basnijholt";
    Nice = 19;
    IOSchedulingClass = "idle";
    ExecStart = lib.getExe (
      pkgs.writeShellApplication {
        name = "prune-worktree-deps";
        runtimeInputs = with pkgs; [
          coreutils
          findutils
        ];
        text = ''
          root=/home/basnijholt/repos/worktrees
          [[ -d $root ]] || exit 0
          cd -P -- "$root"
          shopt -s nullglob dotglob

          for tree in "$PWD"/*; do
            [[ ! -L $tree && -d $tree ]] || continue
            [[ ! -L $tree/.venv && -d $tree/.venv ]] ||
              [[ ! -L $tree/node_modules && -d $tree/node_modules ]] || continue
            recent=$(cd -P -- "$tree" && [[ $PWD == "$tree" ]] &&
              find . -name .git -prune -o -mmin -1440 -printf x -quit) || continue
            [[ -z $recent ]] || continue

            # Skip trees referenced by a readable process cwd or command-line argument.
            while IFS= read -r -d "" entry; do
              [[ $entry != "$tree" && $entry != "$tree/"* ]] || continue 2
            done < <(
              readlink -z -- /proc/[0-9]*/cwd 2>/dev/null || :
              cat -- /proc/[0-9]*/cmdline </dev/null 2>/dev/null
            )

            cd -P -- "$tree" || continue
            [[ $PWD == "$tree" ]] || continue
            for dep in .venv node_modules; do
              [[ ! -L $dep && -d $dep ]] || continue
              rm -rf --one-file-system --preserve-root=all -- "$dep" || continue
              printf 'Removed %q\n' "$tree/$dep"
            done
          done
        '';
      }
    );
  };
  systemd.timers.prune-worktree-deps = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "daily";
      Persistent = true;
      RandomizedDelaySec = "5m";
    };
  };
}
