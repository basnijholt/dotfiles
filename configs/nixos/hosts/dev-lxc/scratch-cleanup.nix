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
      gnugrep
      gnused
      util-linux
    ];
    text = ''
      shopt -s dotglob nullglob
      owner=${lib.escapeShellArg user}
      home=${lib.escapeShellArg config.users.users.${user}.home}
      worktrees="$home/repos/worktrees"
      roots=("$worktrees" "$home/.local/share/Trash/"{files,info} /tmp /dev/shm)
      candidates=()

      # --one-file-system alone does not protect same-device bind mounts.
      mapfile -d "" -t mounts < <(while read -r _ _ _ _ target _; do
        printf '%b\0' "$target"
      done < /proc/self/mountinfo)

      for root in "''${roots[@]}"; do
        [[ -d "$root" ]] && cd -P -- "$root" && [[ $PWD == "$root" ]] || continue
        for entry in ./*; do
          case "''${entry#./}" in t3-token*|sem.*) continue ;; esac
          path="$root/''${entry#./}"
          for target in "''${mounts[@]}"; do [[ "$target/" == "$path/"* ]] && continue 2; done
          protected=$(find "$entry" -xdev \( -newerct '1 day ago' -o ! -user "$owner" -o -type s \) -print -quit) || continue
          [[ -n "$protected" ]] || candidates+=("$path")
        done
      done
      (( ''${#candidates[@]} )) || exit 0

      # Snapshot live paths after the age scan. A process may exit while we read it.
      prefixes=$(printf '%s/\n' "''${roots[@]}" | sed -E 's@[][\.^$*+?(){}|\\]@\\&@g; s@^@^@')
      mapfile -d "" -t busy < <({
        find /proc/[0-9]*/cwd /proc/[0-9]*/fd -maxdepth 1 -type l -printf '%l\0' 2>/dev/null || true
        sed -nE 's@^([^[:blank:]]+[[:blank:]]+){5}(/.*)$@\2@p' /proc/[0-9]*/maps 2>/dev/null | tr '\n' '\0' || true
      } | grep -zE "$prefixes" | sort -zu || true)
      busy=("''${busy[@]% (deleted)}")
      declare -A prune=()
      failed=0
      for path in "''${candidates[@]}"; do
        for target in "''${busy[@]}"; do [[ "$target/" == "$path/"* ]] && continue 2; done
        common=
        if [[ $path == "$worktrees"/* && -f $path/.git ]]; then
          common=$(runuser -u "$owner" -- git -C "$path" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || common=
        fi
        # Only directories need write permission; files may be hard-linked into caches.
        runuser -u "$owner" -- find "$path" -xdev -type d ! -perm -u=w -exec chmod -h u+w -- {} + 2>/dev/null || true
        runuser -u "$owner" -- rm -rf --one-file-system -- "$path" || { failed=1; continue; }
        printf 'Removed %q\n' "$path"
        [[ -z "$common" ]] || prune["$common"]=1
      done
      for common in "''${!prune[@]}"; do
        [[ -d $common ]] || continue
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
  systemd.services.dev-lxc-shm-limit = rec {
    description = "Cap dev-lxc shared memory at 2 GiB";
    wantedBy = [ "sysinit.target" ];
    after = [ "local-fs.target" ];
    before = wantedBy ++ conflicts;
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
    timerConfig.OnCalendar = "daily";
    timerConfig.Persistent = true;
  };
}
