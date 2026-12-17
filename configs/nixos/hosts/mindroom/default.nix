{ lib, pkgs, ... }:

let
  requestLogs = "/home/basnijholt/.mindroom-chat/mindroom_data/logs/llm_requests";
in
{
  imports = [
    # Optional modules (Tier 2)
    # Note: mindroom runs the MindRoom lab and chat runtimes
    ../../optional/git-repo-checkouts.nix
    ../../optional/virtualization.nix
    ../../optional/mindroom-runtime-services.nix
    ../../optional/agent-env.nix

    # Host-specific modules (Tier 3)
    ./networking.nix
    ./secrets-config.nix
    ./mindroom.nix
    ./worker-image-sync.nix
    ./mindroom-chat.nix
    ./tuwunel.nix  # Local Matrix homeserver (MindRoom Tuwunel fork)
    ./caddy.nix
  ];

  # Allow basnijholt passwordless sudo (for mindroom agent)
  security.sudo.extraRules = [{
    users = [ "basnijholt" ];
    commands = [{ command = "ALL"; options = [ "NOPASSWD" ]; }];
  }];

  # MindRoom runtime dependencies
  environment.systemPackages = [ pkgs.ffmpeg-headless pkgs.chromium ];

  # mindroom-chat workers run the locally built mindroom:dev-docs image (on
  # top of mindroom:dev), which exists in no registry. The common weekly
  # `docker system prune --all` deletes every image without a container, so
  # it wiped both whenever no worker was running (2026-10-26, 2026-11-02) and
  # every worker tool call then failed with "pull access denied". Prune only
  # dangling images here; rebuild leftovers still go.
  virtualisation.docker.autoPrune.flags = [ ];

  # Agents' nix-shell and nix develop calls make nix-daemon build and evaluate
  # for them. At the default policy those workers took about a core from the
  # mindroom-chat event loop under load (2026-11-17). SCHED_IDLE lets them run
  # only on CPU nothing else wants, like the agents' own shell jobs (mindroom#4092).
  nix.daemonCPUSchedPolicy = "idle";

  # --- Resource Isolation ---
  # Isolate agent shell subprocesses from mindroom-chat (and from host pc) so
  # parallel pytest/tsc/vitest/eslint runs hit cgroup limits inside
  # mindroom-shells.slice instead of wedging mindroom or pc.
  #
  # Matching host-side Incus config on pc (not managed by NixOS) — merge into
  # `raw.lxc` with `incus config edit mindroom` so existing `raw.lxc` lines are
  # preserved:
  #   raw.lxc: |
  #     lxc.cgroup2.memory.min = 6G
  #     lxc.cgroup2.memory.low = 8G
  #     lxc.cgroup2.memory.max = 44G
  #     lxc.cgroup2.memory.swap.max = 8G
  # Setting memory.max and memory.swap.max explicitly in raw.lxc (rather than
  # Incus's limits.memory, which sets memory.swap.max = 0) keeps a swap budget
  # for non-shell container services (mindroom-shells.slice sets MemorySwapMax=0)
  # while capping the container below pc's 62 GiB RAM; memory.min/memory.low let
  # mindroom-chat's MemoryMin/MemoryLow take effect.

  # common/services.nix enables earlyoom globally, but inside this container it
  # fires before mindroom-shells.slice hits MemoryMax and picks tiny user
  # services (dbus-broker-launch oom_score_adj=200, systemd --user adj=100) over
  # multi-GiB shell workers (adj=0), tearing down the user bus and every shell
  # scope (2026-11-26). Let mindroom-shells.slice MemoryMax + pc's host earlyoom
  # handle OOM instead.
  services.earlyoom.enable = lib.mkForce false;

  # Delegate cgroup v2 controllers so basnijholt's user manager (uid 1000) can
  # enforce CPU, cpuset, IO, memory, and pids limits on mindroom-shells.slice.
  # Override upstream OOMScoreAdjust=100 back to 0 so container-level kernel OOM
  # never penalizes systemd --user above shell workers (adj=0).
  systemd.services."user@1000" = {
    overrideStrategy = "asDropin";
    restartIfChanged = false;
    serviceConfig = {
      Delegate = "cpu cpuset io memory pids";
      OOMScoreAdjust = 0;
    };
  };

  # Override systemd user manager's DefaultOOMScoreAdjust=200 so user-session
  # services (dbus-broker-launch, gpg-agent, etc.) are not killed ahead of
  # shell workers on container-level kernel OOM.
  systemd.user.settings.Manager.DefaultOOMScoreAdjust = 0;

  # Cap agent shell subprocesses at 14 GiB to leave headroom on pc while
  # strata-qwen4-gguf holds ~25 GiB. This also stays well below the 44G
  # container limit with ~15G of non-shell baseline (mindroom-chat, /dev/shm,
  # Docker). Leave threads 0-3 untouched for mindroom-chat and pc interactivity
  # while giving shells 20 threads.
  # Omit MemoryHigh (cgroup v2 MemoryHigh throttles every process in the shared
  # slice at ~95% memory stall between high and max without triggering OOM,
  # freezing even tiny shells). With MemorySwapMax = 0, workers that hit
  # MemoryMax during local test/shell bursts are OOM-killed inside the slice
  # instead of pushing pc into NVMe swap.
  systemd.user.slices.mindroom-shells = {
    description = "MindRoom agent shell subprocesses";
    sliceConfig = {
      MemoryMax = "14G";
      MemorySwapMax = "0";
      AllowedCPUs = "4-23";
      CPUWeight = 1;
      IOWeight = 1;
    };
  };

  # Cgroup v2 memory.min and memory.low are bounded by ancestor values, so
  # propagate them onto system.slice for mindroom-chat.service below.
  systemd.slices.system = {
    overrideStrategy = "asDropin";
    sliceConfig = {
      MemoryMin = "4G";
      MemoryLow = "6G";
    };
  };

  # Protect mindroom-chat from agent shell pressure and point its shell runner
  # at basnijholt's user manager and mindroom-shells.slice. Negative
  # OOMScoreAdjust is ignored in an unprivileged Incus container, so OOM
  # protection relies on mindroom-shells.slice's MemoryMax + host earlyoom's --avoid.
  # ExecStopPost tears down mindroom-shells.slice on stop/restart so shells
  # moved out of mindroom-chat's cgroup do not outlive the service.
  systemd.services.mindroom-chat = {
    after = [ "user@1000.service" ];
    wants = [ "user@1000.service" ];
    serviceConfig = {
      Environment = [
        "XDG_RUNTIME_DIR=/run/user/1000"
        "MINDROOM_SHELL_SYSTEMD_SLICE=mindroom-shells.slice"
      ];
      ExecStopPost = "-${pkgs.systemd}/bin/systemctl --user stop mindroom-shells.slice";
      MemoryMin = "4G";
      MemoryLow = "6G";
      CPUWeight = 1000;
      IOWeight = 1000;
    };
  };

  # Prune orphaned pytest tmpfs directories in /dev/shm left behind by killed
  # runs so stale fixtures do not fill container RAM and swap.
  systemd.services.mindroom-shm-cleanup = {
    description = "Prune orphaned pytest directories in /dev/shm";
    path = [ pkgs.coreutils pkgs.findutils ];
    serviceConfig = {
      Type = "oneshot";
      User = "basnijholt";
      Group = "users";
    };
    script = ''
      base="/dev/shm/pytest-of-basnijholt"
      if [ ! -d "$base" ] || [ -L "$base" ]; then exit 0; fi
      failed=0
      for dir in "$base"/pytest-[0-9]*; do
        if [ ! -d "$dir" ] || [ -L "$dir" ]; then continue; fi
        if [ -f "$dir/.lock" ] && [ ! -L "$dir/.lock" ]; then
          pid=""
          { read -r pid < "$dir/.lock"; } 2>/dev/null || true
          if [[ "$pid" =~ ^[1-9][0-9]*$ ]] && kill -0 "$pid" 2>/dev/null; then continue; fi
        fi
        if [ -n "$(find "$dir" -mmin -15 -print -quit 2>/dev/null)" ]; then continue; fi
        chmod -R u+rwX -- "$dir" || true
        if ! rm -rf -- "$dir"; then
          echo "mindroom-shm-cleanup: failed to remove $dir" >&2
          failed=1
        fi
      done
      exit "$failed"
    '';
  };

  systemd.timers.mindroom-shm-cleanup = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "15min";
      OnUnitActiveSec = "15min";
    };
  };

  # Finals are published atomically by the logger and are never edited in place.
  systemd.services.mindroom-request-archive = {
    description = "Archive finalized request logs onto the replicated guest rootfs";
    path = [
      pkgs.coreutils
      pkgs.diffutils
    ];
    unitConfig = {
      ConditionPathIsMountPoint = requestLogs;
      ConditionPathIsSymbolicLink = "!${requestLogs}";
    };
    serviceConfig = {
      Type = "oneshot";
      User = "basnijholt";
      Group = "users";
      WorkingDirectory = requestLogs;
      StateDirectory = "mindroom-request-archives";
      StateDirectoryMode = "0700";
      UMask = "0077";
    };
    script = ''
      # systemd runs just one instance. An interrupted copy can reuse this slot.
      tmp="$STATE_DIRECTORY/.incoming"
      clear_tmp() {
        if [[ -e "$tmp" || -L "$tmp" ]]; then unlink -- "$tmp"; fi
      }
      clear_tmp
      archive_one() {
        local src="$1" dest="$STATE_DIRECTORY/''${1##*/}" candidate
        candidate="$dest"
        if [[ ! -e "$dest" && ! -L "$dest" ]]; then
          cp -P -- "$src" "$tmp" || return 1
          candidate="$tmp"
        fi
        [[ ! -L "$candidate" && -f "$candidate" ]] && cmp -s -- "$src" "$candidate" || return 1
        if [[ "$candidate" == "$tmp" ]]; then
          chmod 0600 -- "$tmp" && ln -T -- "$tmp" "$dest" || return 1
        fi
        # Persist the verified file and its directory entry before replacing the source.
        sync -- "$dest" "$STATE_DIRECTORY" && ln -sTf -- "$dest" "$src"
      }
      failed=0
      for src in ./llm-requests-*.jsonl.zst; do
        [[ "$src" =~ ^\./llm-requests-[0-9]{4}-[0-9]{2}-[0-9]{2}\.jsonl\.zst$ && ! -L "$src" && -f "$src" ]] || continue
        if ! archive_one "$src"; then
          echo "Could not safely archive $src; leaving it in scratch" >&2
          failed=1
        fi
        clear_tmp
      done
      exit "$failed"
    '';
  };

  systemd.timers.mindroom-request-archive = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 00:45:00";
      Persistent = true;
    };
  };

  # libstdc++.so.6 for Python packages (numpy, qdrant-client, chromadb)
  # that link against it. Without this, uv run / pytest fail with import errors.
  environment.variables.LD_LIBRARY_PATH = "${pkgs.stdenv.cc.cc.lib}/lib";
}
