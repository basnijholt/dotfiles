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
      util-linux
    ];
    text = ''
      shopt -s dotglob nullglob
      owner=${lib.escapeShellArg user}
      home=${lib.escapeShellArg config.users.users.${user}.home}
      repos="$home/repos"
      prune=false
      failed=0

      for root in "$repos/worktrees" "$home/.local/share/Trash/"{files,info} /tmp /dev/shm; do
        # Pin the parent directory and reject redirected cleanup roots.
        [[ -d "$root" ]] && cd -P -- "$root" && [[ $PWD == "$root" ]] || continue
        for entry in ./*; do
          path="$root/''${entry#./}"
          # --one-file-system alone does not protect same-device bind mounts.
          while read -r _ _ _ _ target _; do
            printf -v target '%b' "$target"
            case "$target" in "$path"|"$path/"*) continue 2 ;; esac
          done < /proc/self/mountinfo

          protected=$(find "$entry" -xdev \( -newermt '1 day ago' -o ! -user "$owner" \
            -o -type s -o -name 'ssh-*' -o -name 'tmux-*' -o -name 't3-token*' \
            -o -name '.X*' -o -name 'systemd-private-*' \) -print -quit) || continue
          [[ -z "$protected" ]] || continue

          # Processes can exit mid-scan. NUL delimiters preserve filenames verbatim.
          while IFS= read -r -d "" target; do
            case "$target" in "$path"|"$path/"*|"$path (deleted)") continue 2 ;; esac
          done < <(find /proc/[0-9]*/cwd /proc/[0-9]*/fd -maxdepth 1 -type l -printf '%l\0' 2>/dev/null)

          if runuser -u "$owner" -- rm -rf --one-file-system -- "$entry"; then
            printf 'Removed %q\n' "$path"
            if [[ $root == "$repos/worktrees" ]]; then prune=true; fi
          else
            failed=1
          fi
        done
      done

      if "$prune"; then
        for repo in "$repos"/* "$repos"/dev/*; do
          [[ ! -L "$repo" && ! -L "$repo/.git" && -d "$repo/.git/worktrees" ]] || continue
          runuser -u "$owner" -- git -C "$repo" worktree prune --expire now || failed=1
        done
      fi
      exit "$failed"
    '';
  };
in
{
  # Container boot skips boot.devShmSize. Resize the existing tmpfs before user services.
  # An absolute 2 GiB leaves 10 GiB of the Incus limit for T3 Code and test workers.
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
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${lib.getExe' pkgs.util-linux "mount"} -t tmpfs -o remount,nosuid,nodev,size=2G tmpfs /dev/shm";
    };
  };

  systemd.services.dev-lxc-scratch-cleanup = {
    description = "Remove idle dev-lxc scratch entries";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = lib.getExe cleanup;
      Nice = 19;
      IOSchedulingClass = "idle";
    };
  };

  systemd.timers.dev-lxc-scratch-cleanup = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "daily";
      Persistent = true;
    };
  };
}
