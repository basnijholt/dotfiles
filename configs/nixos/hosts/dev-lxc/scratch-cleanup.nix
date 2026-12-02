# Keep this out of default.nix, which docker-lxc also imports.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  user = "basnijholt";
  cleanup = pkgs.writeShellApplication {
    name = "dev-lxc-scratch-cleanup";
    runtimeInputs = with pkgs; [
      coreutils
      findutils
      git
      gnused
      util-linux
    ];
    text = ''
      shopt -s dotglob nullglob
      owner=${lib.escapeShellArg user}
      home=${lib.escapeShellArg config.users.users.${user}.home}
      worktrees="$home/repos/worktrees"
      candidates=()
      pin_root() { [[ -d "$1" ]] && cd -P -- "$1" && [[ $PWD == "$1" ]]; }

      # --one-file-system alone does not protect same-device bind mounts.
      mapfile -d "" -t mounts < <(while read -r _ _ _ _ target _; do
        printf '%b\0' "$target"
      done < /proc/self/mountinfo)

      for root in "$worktrees" "$home/.local/share/Trash/"{files,info} /tmp /dev/shm; do
        pin_root "$root" || continue
        for entry in ./*; do
          path="$root/''${entry#./}"
          for target in "''${mounts[@]}"; do
            [[ "$target/" == "$path/"* ]] && continue 2
          done
          protected=$(find "$entry" -xdev \( -newermt '1 day ago' -o ! -user "$owner" \
            -o -type s -o -name 'ssh-*' -o -name 'tmux-*' -o -name 't3-token*' \
            -o -name '.X*' -o -name 'systemd-private-*' \) -print -quit) || continue
          [[ -n "$protected" ]] || candidates+=("$path")
        done
      done
      (( ''${#candidates[@]} )) || exit 0

      # Snapshot live paths after the age scan. A process may exit while we read it.
      mapfile -d "" -t busy < <({
        find /proc/[0-9]*/cwd /proc/[0-9]*/fd -maxdepth 1 -type l -printf '%l\0' 2>/dev/null || true
        sed -nE 's@^([^[:blank:]]+[[:blank:]]+){5}(/.*)$@\2@p' /proc/[0-9]*/maps 2>/dev/null | tr '\n' '\0' || true
      } | sort -zu)
      declare -A prune=()
      failed=0
      for path in "''${candidates[@]}"; do
        mapped="''${path//$'\n'/\\012}"
        for target in "''${busy[@]}"; do
          [[ "$target/" == "$path/"* || "$target/" == "$mapped/"* ]] && continue 2
          case "''${target% (deleted)}" in "$path"|"$mapped") continue 2 ;; esac
        done
        pin_root "''${path%/*}" || continue
        entry="./''${path##*/}"
        common=
        if [[ $PWD == "$worktrees" && ! -L $entry && -f $entry/.git && ! -L $entry/.git ]]; then
          common=$(runuser -u "$owner" -- git -C "$entry" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || common=
        fi
        runuser -u "$owner" -- rm -rf --one-file-system -- "$entry" || { failed=1; continue; }
        printf 'Removed %q\n' "$path"
        [[ -z "$common" ]] || prune["$common"]=1
      done
      for common in "''${!prune[@]}"; do
        runuser -u "$owner" -- git --git-dir="$common" worktree prune --expire now || failed=1
      done
      exit "$failed"
    '';
  };
in
{
  # Container boot skips boot.devShmSize. Resize the existing tmpfs before user services.
  # An absolute 2 GiB leaves 10 GiB of the Incus limit for T3 Code and test workers.
  # A failed resize is non-fatal; reboot retries on an empty tmpfs.
  systemd.services.dev-lxc-shm-limit = {
    description = "Cap dev-lxc shared memory at 2 GiB";
    wantedBy = [ "sysinit.target" ];
    after = [ "local-fs.target" ];
    before = [
      "sysinit.target"
      "shutdown.target"
    ];
    conflicts = [ "shutdown.target" ];
    unitConfig.DefaultDependencies = false;
    serviceConfig.Type = "oneshot";
    serviceConfig.RemainAfterExit = true;
    serviceConfig.ExecStart = "-${lib.getExe' pkgs.util-linux "mount"} -t tmpfs -o remount,nosuid,nodev,size=2G tmpfs /dev/shm";
  };

  systemd.services.dev-lxc-scratch-cleanup = {
    description = "Remove idle dev-lxc scratch entries";
    serviceConfig.Type = "oneshot";
    serviceConfig.ExecStart = lib.getExe cleanup;
    serviceConfig.Nice = 19;
    serviceConfig.IOSchedulingClass = "idle";
  };

  systemd.timers.dev-lxc-scratch-cleanup = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "daily";
      Persistent = true;
    };
  };
}
