{ pkgs, ... }:

let
  replicationPath = with pkgs; [
    coreutils
    gawk
    gnugrep
    lz4
    lzop
    mbuffer
    openssh
    sanoid
    util-linux
    zfs
  ];

  setBackupQuota = pkgs.writeShellScript "nas-set-backup-quota" ''
    target="$1"
    pool="$2"
    shift 2
    # Bound the number of digits so doubling can't overflow Bash arithmetic.
    if ! size="$(timeout 30 "$@" zpool list -Hp -o size "$pool")" || [[ ! "$size" =~ ^[1-9][0-9]{0,17}$ ]]; then
      echo "WARNING: could not read $pool size; leaving $target quota unchanged" >&2
      exit 0
    fi
    zfs set quota="$((2 * size))" "$target" ||
      echo "WARNING: could not set $target quota; continuing backup" >&2
  '';

  remoteQuota =
    host: key: source:
    "${setBackupQuota} tank/backups/${host} zroot ssh -i ${key} -o BatchMode=yes -o ConnectTimeout=10 ${source}";

  # Drop when nixpkgs ships sanoid > 2.3.0.
  syncoidBookmarkFix = pkgs.sanoid.overrideAttrs (old: {
    patches = (old.patches or [ ]) ++ [
      (pkgs.fetchpatch {
        url = "https://github.com/jimsalterjrs/sanoid/commit/89d3cbcda381f3ddbceea66913b7d7a62af42841.patch";
        hash = "sha256-cF0RXuNGJKN7SFLMGfhhnYpKHA5s0r5jpH/fcRGRXx4=";
      })
    ];
  });

  syncoidCommon = [
    "--recursive"
    "--compress=lz4"
  ];

  syncoidVolume = [ "--compress=lz4" ];

  syncoidSsdExcludes = [
    "--exclude-datasets=^ssd/scratch($|/)" # Local-only development data
    # Keep Incus storage backed up: it is part of restore fidelity.
    # The nix-cache container is rebuildable and large, so skip only that
    # container dataset instead of excluding all Incus storage.
    "--exclude-datasets=^ssd/incus/containers/nix-cache($|/)"
  ];

  mkSyncoidArgs = extraArgs: pkgs.lib.escapeShellArgs (syncoidCommon ++ extraArgs);
  mkSyncoidCommonArgs = mkSyncoidArgs [ ];
  # The ssd pool root is its own encryption root, created fresh rather than
  # received, so it shares no snapshot with the root of either mirror. It
  # holds no data; only its children are replicated.
  mkSyncoidSsdArgs = mkSyncoidArgs (syncoidSsdExcludes ++ [ "--skip-parent" ]);
  mkSyncoidVolumeArgs = pkgs.lib.escapeShellArgs syncoidVolume;
  unmountedReceiveOptions = pkgs.lib.escapeShellArg "u o mountpoint=none o readonly=on";
  unmountedVolumeReceiveOptions = pkgs.lib.escapeShellArg "u o readonly=on";

  nucReplicationKey = "/etc/ssh/nas-replication-nuc-ed25519";

  # The always-on LAN hosts are replicated by pull, not push: sources hold
  # no NAS credentials at all. The NAS connects to a dedicated non-root
  # user with delegated zfs send rights on each source
  # (optional/zfs-replication-source.nix), so even a fully compromised
  # source cannot reach this pool or the NAS-side snapshots protecting its
  # own backups. Keys are generated on the NAS and never leave it; the
  # addresses are router-pinned DHCP leases, static on purpose (name
  # resolution failures must not break replication).
  pullSources = {
    pc = {
      addr = "192.168.1.5";
      key = "/etc/ssh/nas-replication-pc-ed25519";
      onCalendar = "*-*-* 01:15:00";
    };
    nuc = {
      addr = "192.168.1.2";
      # Not nas-replication-nuc-ed25519: that is the legacy RSA key the
      # ssd-mirror push job uses to reach root@nuc.
      key = "/etc/ssh/nas-replication-nuc-pull-ed25519";
      onCalendar = "*-*-* 01:25:00";
    };
    hp = {
      addr = "192.168.1.3";
      key = "/etc/ssh/nas-replication-hp-ed25519";
      onCalendar = "*-*-* 01:35:00";
    };
    pi4 = {
      addr = "192.168.1.7";
      key = "/etc/ssh/nas-replication-pi4-ed25519";
      onCalendar = "*-*-* 01:45:00";
    };
  };

  # Pull one host's zroot datasets into tank/backups/<host>. home, var and
  # root are the restore set; zroot/nix is rebuildable. incus joins
  # automatically once a source grows a zroot/incus dataset.
  mkPullService = host: src: {
    description = "Pull ${host} zroot datasets over SSH";
    restartIfChanged = false;
    wants = [
      "network-online.target"
      "zfs.target"
    ];
    after = [
      "network-online.target"
      "zfs.target"
    ];
    unitConfig = {
      ConditionPathExists = src.key;
      OnFailure = [ "nas-health-alert@%n.service" ];
    };
    path = replicationPath;
    script = ''
      set -euo pipefail

      zfs list tank/backups/${host} >/dev/null
      ${remoteQuota host src.key "nas-replication@${src.addr}"}

      # --no-privilege-elevation: the remote user is non-root on purpose
      # and must never attempt sudo; its zfs rights are delegated.
      datasets="home var root"
      if ssh -i ${src.key} -o BatchMode=yes -o ConnectTimeout=10 \
          nas-replication@${src.addr} zfs list zroot/incus >/dev/null 2>&1; then
        datasets="$datasets incus"
      fi

      failed=0
      for dataset in $datasets; do
        dataset_args=()
        volumes=""
        if [ "$dataset" = incus ]; then
          # Incus ZFS VM disks are ZVOLs named *.block. A ZVOL cannot accept
          # the mountpoint=none receive override used to keep filesystem
          # backups unmounted, so exclude disks from the recursive filesystem
          # pass and replicate each one separately with volume-safe options.
          dataset_args+=(--exclude-datasets='\.block$')
          if ! volumes="$(
            ssh -i ${src.key} -o BatchMode=yes -o ConnectTimeout=10 \
              nas-replication@${src.addr} \
              zfs list -H -r -t volume -o name zroot/incus
          )"; then
            echo "ERROR: ${host} could not list ZVOLs below zroot/incus" >&2
            failed=1
          fi
        fi

        # Replicate independent siblings after a failure, then fail the unit so
        # the notification still reports the incomplete run.
        if ! syncoid ${mkSyncoidCommonArgs} \
          "''${dataset_args[@]}" \
          --no-privilege-elevation \
          --recvoptions=${unmountedReceiveOptions} \
          --sshkey=${src.key} \
          --sshport=22 \
          --sshoption=BatchMode=yes \
          --sshoption=ConnectTimeout=10 \
          --sshoption=ServerAliveInterval=30 \
          --sshoption=ServerAliveCountMax=3 \
          nas-replication@${src.addr}:zroot/"$dataset" tank/backups/${host}/"$dataset"; then
          echo "ERROR: ${host} replication failed for zroot/$dataset" >&2
          failed=1
        fi

        if [ "$dataset" = incus ]; then
          while IFS= read -r volume; do
            [ -n "$volume" ] || continue
            target_volume="tank/backups/${host}/''${volume#zroot/}"
            if ! syncoid ${mkSyncoidVolumeArgs} \
              --no-privilege-elevation \
              --recvoptions=${unmountedVolumeReceiveOptions} \
              --sshkey=${src.key} \
              --sshport=22 \
              --sshoption=BatchMode=yes \
              --sshoption=ConnectTimeout=10 \
              --sshoption=ServerAliveInterval=30 \
              --sshoption=ServerAliveCountMax=3 \
              nas-replication@${src.addr}:"$volume" "$target_volume"; then
              echo "ERROR: ${host} replication failed for $volume" >&2
              failed=1
            fi
          done <<< "$volumes"
        fi
      done

      exit "$failed"
    '';
    serviceConfig = {
      Type = "oneshot";
      User = "root";
      TimeoutStartSec = "infinity";
    };
  };

  mkPullTimer = src: {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = src.onCalendar;
      Persistent = true;
      RandomizedDelaySec = "15m";
    };
  };
  hetznerReplicationKey = "/etc/ssh/nas-replication-hetzner-ed25519";
  hetznerHost = "100.64.0.32";
  hetznerMatrixReplicationKey = "/etc/ssh/nas-replication-hetzner-matrix-ed25519";

  hetznerSaasKey = "/etc/ssh/nas-replication-hetzner-saas-ed25519";

  # hetzner-saas via its tailnet IP; the from= pin in root's
  # authorized_keys there is the NAS's stable tailnet IP (100.64.0.1).
  hetznerSaasHost = "100.64.0.2";

  # hetzner-matrix (mindroom.chat), via its tailnet IP. Both ends have stable
  # tailscale addresses, so the from= pin in root's authorized_keys there is
  # the NAS's tailnet IP (100.64.0.1) and survives home WAN IP changes. A
  # DDNS name cannot serve as that pin: sshd from= matches the connecting
  # IP's reverse DNS, never a forward lookup. If the server is recreated and
  # rejoins the tailnet as a new node, update this IP and the remote pin.
  hetznerMatrixHost = "100.64.0.36";

  # The outbound key files intentionally live outside this repo. Their services
  # skip via ConditionPathExists while a key is missing (e.g. after a reinstall
  # before secret staging), which never fails a unit and so never alerts. The
  # watchdog checks presence so a forgotten key becomes an alert instead of
  # silently absent replication.
  watchedReplicationKeys = [
    {
      label = "nuc outbound ssd-mirror key";
      path = nucReplicationKey;
    }
    {
      label = "hetzner outbound replication key";
      path = hetznerReplicationKey;
    }
    {
      label = "hetzner-matrix outbound replication key";
      path = hetznerMatrixReplicationKey;
    }
    {
      label = "hetzner-saas outbound backup key";
      path = hetznerSaasKey;
    }
  ]
  ++ pkgs.lib.mapAttrsToList (host: src: {
    label = "${host} outbound pull key";
    path = src.key;
  }) pullSources;

  # Syncoid creates its own sync snapshot on every run, so the backup-target
  # freshness checks stay green even if sanoid stops autosnapshotting. Check
  # the source datasets for recent sanoid-named snapshots separately. Sanoid
  # runs every 10 minutes, so 2 hours is generous for frequent snapshots.
  watchedAutosnapSources = [
    {
      label = "tank sanoid autosnaps";
      dataset = "tank";
      maxAgeHours = 2;
    }
    {
      label = "ssd sanoid autosnaps";
      dataset = "ssd";
      maxAgeHours = 2;
    }
    # Per-dataset recursion means a fresh parent cannot attest to its children.
    {
      label = "ssd docker container autosnaps";
      dataset = "ssd/incus/containers/docker";
      maxAgeHours = 2;
    }
    {
      label = "ssd docker data autosnaps";
      dataset = "ssd/docker/data";
      maxAgeHours = 2;
    }
    {
      label = "ssd docker stacks autosnaps";
      dataset = "ssd/docker/stacks";
      maxAgeHours = 2;
    }
    {
      label = "ssd dev-lxc autosnaps";
      dataset = "ssd/incus/containers/dev-lxc";
      maxAgeHours = 26; # Daily cadence plus 2 hours of grace.
    }
  ]
  # A replicated autosnap_* check detects a dead sanoid on a pull source:
  # the pull job's own sync snapshots keep the mirror freshness checks
  # green even if the source stops snapshotting. Hourly snaps plus a daily
  # pull put the newest replicated autosnap at ~26h worst case.
  ++ pkgs.lib.mapAttrsToList (host: src: {
    label = "${host} replicated autosnaps";
    dataset = "tank/backups/${host}/home";
    maxAgeHours = 30;
  }) pullSources;

  watchedBackupDatasets = [
    {
      label = "local ssd mirror";
      dataset = "tank/backups/ssd";
      maxAgeHours = 36;
      deferDuringTankScan = true;
    }
    {
      # Check the child separately; a fresh sibling can mask its stale state.
      label = "local ssd docker container mirror";
      dataset = "tank/backups/ssd/incus/containers/docker";
      maxAgeHours = 36;
      deferDuringTankScan = true;
    }
    {
      label = "hetzner websites";
      dataset = "tank/backups/hetzner";
      maxAgeHours = 48;
    }
    # Watch the hetzner-matrix children separately: both come from the same
    # pull job, but a per-dataset check keeps a fresh var snapshot from
    # masking a stale tuwunel one (or vice versa).
    {
      label = "hetzner-matrix tuwunel";
      dataset = "tank/backups/hetzner-matrix/tuwunel";
      maxAgeHours = 48;
    }
    {
      label = "hetzner-matrix var";
      dataset = "tank/backups/hetzner-matrix/var";
      maxAgeHours = 48;
    }
    {
      label = "hetzner-saas var";
      dataset = "tank/backups/hetzner-saas/var";
      maxAgeHours = 48;
    }
  ]
  # Pull-source mirrors, watched per dataset like hetzner-matrix so one
  # fresh dataset cannot mask a stale sibling. incus mirrors are
  # conditional datasets and deliberately unwatched.
  ++ pkgs.lib.concatLists (
    pkgs.lib.mapAttrsToList (
      host: src:
      map
        (d: {
          label = "${host} ${d} mirror";
          dataset = "tank/backups/${host}/${d}";
          maxAgeHours = 48;
        })
        [
          "home"
          "var"
          "root"
        ]
    ) pullSources
  );

  # Keep tank/backups/ssd mounted as a filesystem: the B2 rclone job reads
  # from this replicated mirror on purpose, instead of racing the live Docker
  # mounts while they are changing. Do not switch this mirror root to
  # mountpoint=none without moving the B2 design at the same time.

  watchdogChecks = pkgs.lib.concatMapStringsSep "\n" (entry: ''
    check_dataset ${pkgs.lib.escapeShellArg entry.label} ${pkgs.lib.escapeShellArg entry.dataset} ${toString entry.maxAgeHours} ${
      if entry.deferDuringTankScan or false then "1" else "0"
    }
  '') watchedBackupDatasets;

  watchdogAutosnapChecks = pkgs.lib.concatMapStringsSep "\n" (entry: ''
    check_autosnap ${pkgs.lib.escapeShellArg entry.label} ${pkgs.lib.escapeShellArg entry.dataset} ${toString entry.maxAgeHours}
  '') watchedAutosnapSources;

  watchdogKeyChecks = pkgs.lib.concatMapStringsSep "\n" (entry: ''
    check_key ${pkgs.lib.escapeShellArg entry.label} ${pkgs.lib.escapeShellArg entry.path}
  '') watchedReplicationKeys;

  replicationWatchdog = pkgs.writeShellScript "nas-replication-watchdog" ''
    set -euo pipefail

    now="$(${pkgs.coreutils}/bin/date +%s)"
    failed=0

    tank_scan_active() {
      zpool status tank 2>/dev/null | ${pkgs.gnugrep}/bin/grep -Eq 'scan: (scrub|resilver) in progress'
    }

    check_dataset() {
      label="$1"
      dataset="$2"
      max_age_hours="$3"
      defer_during_tank_scan="''${4:-0}"

      if ! zfs list -H -o name "$dataset" >/dev/null 2>&1; then
        echo "MISSING $label: $dataset does not exist"
        failed=1
        return
      fi

      latest="$(
        zfs list -H -p -t snapshot -r -o creation,name -s creation "$dataset" 2>/dev/null \
          | ${pkgs.coreutils}/bin/tail -n 1 \
          || true
      )"

      if [ -z "$latest" ]; then
        echo "STALE $label: no snapshots under $dataset"
        failed=1
        return
      fi

      latest_epoch="$(printf '%s\n' "$latest" | ${pkgs.gawk}/bin/awk '{ print $1 }')"
      latest_snapshot="$(printf '%s\n' "$latest" | ${pkgs.gawk}/bin/awk '{ print $2 }')"
      age_hours=$(( (now - latest_epoch) / 3600 ))

      if [ "$age_hours" -gt "$max_age_hours" ]; then
        if [ "$defer_during_tank_scan" = 1 ] && tank_scan_active; then
          echo "DEFERRED $label freshness alert: $dataset is ''${age_hours}h old while tank is scrubbing or resilvering"
          return
        fi

        echo "STALE $label: newest snapshot $latest_snapshot is ''${age_hours}h old; limit is ''${max_age_hours}h"
        failed=1
        return
      fi

      echo "OK $label: newest snapshot $latest_snapshot is ''${age_hours}h old; limit is ''${max_age_hours}h"
    }

    check_autosnap() {
      label="$1"
      dataset="$2"
      max_age_hours="$3"

      # With -t snapshot, -d 1 lists only this dataset's own snapshots (child
      # datasets sit at depth 1, so their snapshots are at depth 2; verified
      # live on the nas). The exact prefix match below keeps a fresh child
      # autosnap from masking a stale root even if that depth behavior ever
      # changes, instead of relying on it.
      latest="$(
        zfs list -H -p -t snapshot -d 1 -o creation,name -s creation "$dataset" 2>/dev/null \
          | ${pkgs.gawk}/bin/awk -v prefix="$dataset@autosnap_" 'index($2, prefix) == 1' \
          | ${pkgs.coreutils}/bin/tail -n 1 \
          || true
      )"

      if [ -z "$latest" ]; then
        echo "STALE $label: no autosnap snapshots on $dataset"
        failed=1
        return
      fi

      latest_epoch="$(printf '%s\n' "$latest" | ${pkgs.gawk}/bin/awk '{ print $1 }')"
      latest_snapshot="$(printf '%s\n' "$latest" | ${pkgs.gawk}/bin/awk '{ print $2 }')"
      age_hours=$(( (now - latest_epoch) / 3600 ))

      if [ "$age_hours" -gt "$max_age_hours" ]; then
        echo "STALE $label: newest autosnap $latest_snapshot is ''${age_hours}h old; limit is ''${max_age_hours}h"
        failed=1
        return
      fi

      echo "OK $label: newest autosnap $latest_snapshot is ''${age_hours}h old; limit is ''${max_age_hours}h"
    }

    check_key() {
      label="$1"
      key_path="$2"

      if [ ! -f "$key_path" ]; then
        echo "MISSING $label: $key_path does not exist; its replication service is silently skipping"
        failed=1
        return
      fi

      echo "OK $label: $key_path exists"
    }

    ${watchdogChecks}
    ${watchdogAutosnapChecks}
    ${watchdogKeyChecks}

    if [ "$failed" -ne 0 ]; then
      exit 1
    fi
  '';
in
{
  # LAN pulls include home; only those trees keep the long backup window.
  services.sanoid.datasets = pkgs.lib.mapAttrs' (
    host: _:
    pkgs.lib.nameValuePair "tank/backups/${host}/home" {
      useTemplate = [ "nas-backup-prune" ];
      recursive = true;
      weekly = 52;
      monthly = 12;
    }
  ) pullSources;

  environment.systemPackages = with pkgs; [
    sanoid
    lz4
    lzop
    mbuffer
  ];

  # No inbound root SSH: since the LAN hosts moved from push (root@nas) to
  # pull, nothing legitimate logs in to this machine as root anymore, so
  # the former "Match User root Address 192.168.1.0/24" carve-out is gone
  # and the shared default root-login denial applies unconditionally.

  systemd.services.nas-replicate-ssd-local = {
    description = "Replicate local ssd pool into tank backup dataset";
    restartIfChanged = false;
    wants = [ "zfs.target" ];
    after = [ "zfs.target" ];
    unitConfig.OnFailure = [ "nas-health-alert@%n.service" ];
    path = replicationPath;
    script = ''
      set -euo pipefail

      zfs list ssd >/dev/null
      zfs list tank/backups/ssd >/dev/null

      tank_health="$(zpool list -H -o health tank)"
      if [ "$tank_health" != ONLINE ]; then
        echo "DEFERRED local SSD replication: tank health is $tank_health"
        exit 0
      fi
      if zpool status tank | grep -Eq 'scan: (scrub|resilver) in progress'; then
        echo "DEFERRED local SSD replication: tank is scrubbing or resilvering"
        exit 0
      fi

      # Serialize both SSD replication jobs and Sanoid pruning to protect
      # each running job's selected snapshots, including its send base.
      exec 9>/run/lock/nas-ssd-replication.lock
      flock 9

      ${setBackupQuota} tank/backups/ssd ssd
      syncoid ${mkSyncoidSsdArgs} ssd tank/backups/ssd

      # syncoid gives newly received Incus children canmount=on and a real
      # mountpoint under the mirror root, but tank/backups/ssd is readonly=on,
      # so `zfs mount -a` cannot create their mountpoint directories. That
      # fails zfs-mount.service, which fails the whole nixos-rebuild switch and
      # blocks comin deploys. Cannot fix this with --recvoptions mountpoint=none
      # because docker/* must stay mounted for the B2 job, so normalize only the
      # Incus subtree. `zfs set` has no recursive flag.
      if zfs list tank/backups/ssd/incus >/dev/null 2>&1; then
        zfs list -H -o name -r tank/backups/ssd/incus | while read -r dataset; do
          zfs set canmount=noauto "$dataset"
        done
      fi
    '';
    serviceConfig = {
      Type = "oneshot";
      User = "root";
      TimeoutStartSec = "infinity";
    };
  };

  systemd.timers.nas-replicate-ssd-local = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 00:30:00";
      Persistent = true;
      RandomizedDelaySec = "15m";
    };
  };

  systemd.services.nas-replicate-ssd-to-nuc = {
    description = "Replicate ssd pool to NUC over SSH";
    restartIfChanged = false;
    wants = [
      "network-online.target"
      "zfs.target"
    ];
    after = [
      "network-online.target"
      "zfs.target"
    ];
    unitConfig = {
      ConditionPathExists = nucReplicationKey;
      OnFailure = [ "nas-health-alert@%n.service" ];
    };
    path = replicationPath;
    script = ''
      set -euo pipefail

      zfs list ssd >/dev/null

      # Serialize with nas-replicate-ssd-local; see the matching comment there.
      exec 9>/run/lock/nas-ssd-replication.lock
      flock 9

      # Nothing on the nuc prunes this mirror's replicated autosnap_*
      # snapshots (nuc's sanoid deliberately excludes zroot/backups), so
      # trim it to the source's retention here — without this the mirror
      # accumulates every ssd snapshot forever.
      # Raw sends (-w) keep the ssd pool's encryption: the nuc stores only
      # ciphertext and never holds the key, so restoring from it needs the
      # ssd passphrase.
      # --no-sync-snap: send up to the newest existing snapshot. Both ssd jobs
      # run as host nas, so with sync snapshots of its own this job would
      # prune the local job's syncoid_nas_ incremental base. A replicated
      # dataset without any snapshot fails the run; Sanoid snapshots every
      # dataset included in this SSD mirror.
      ${syncoidBookmarkFix}/bin/syncoid ${mkSyncoidSsdArgs} \
        --sendoptions=w \
        --no-sync-snap \
        --create-bookmark \
        --delete-target-snapshots \
        --recvoptions=${unmountedReceiveOptions} \
        --sshkey=${nucReplicationKey} \
        --sshport=22 \
        --sshoption=BatchMode=yes \
        --sshoption=ConnectTimeout=10 \
        --sshoption=ServerAliveInterval=30 \
        --sshoption=ServerAliveCountMax=3 \
        ssd root@192.168.1.2:zroot/backups

      # Keep the newest source bookmark per dataset as an incremental base.
      older_bookmarks="$(zfs list -H -r -t bookmark -o name -S createtxg ssd \
        | gawk -F '#' 'NF == 2 && seen[$1]++')"
      while IFS= read -r bookmark; do
        [ -n "$bookmark" ] || continue
        zfs destroy "$bookmark"
      done <<< "$older_bookmarks"
    '';
    serviceConfig = {
      Type = "oneshot";
      User = "root";
      TimeoutStartSec = "infinity";
    };
  };

  systemd.timers.nas-replicate-ssd-to-nuc = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 00:35:00";
      Persistent = true;
      RandomizedDelaySec = "15m";
    };
  };

  systemd.services.nas-replicate-hetzner-websites = {
    description = "Pull Hetzner website backups over SSH";
    restartIfChanged = false;
    wants = [
      "network-online.target"
      "zfs.target"
    ];
    after = [
      "network-online.target"
      "zfs.target"
    ];
    unitConfig = {
      ConditionPathExists = hetznerReplicationKey;
      OnFailure = [ "nas-health-alert@%n.service" ];
    };
    path = replicationPath;
    script = ''
      set -euo pipefail

      zfs list tank/backups/hetzner >/dev/null
      ${remoteQuota "hetzner" hetznerReplicationKey "root@${hetznerHost}"}

      # The tailnet route matches the NAS IP pinned in authorized_keys.
      syncoid ${mkSyncoidCommonArgs} \
        --sshkey=${hetznerReplicationKey} \
        --sshport=22 \
        --sshoption=BatchMode=yes \
        --sshoption=ConnectTimeout=10 \
        --sshoption=ServerAliveInterval=30 \
        --sshoption=ServerAliveCountMax=3 \
        root@${hetznerHost}:zroot/websites tank/backups/hetzner
    '';
    serviceConfig = {
      Type = "oneshot";
      User = "root";
      TimeoutStartSec = "infinity";
    };
  };

  systemd.timers.nas-replicate-hetzner-websites = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 00:45:00";
      Persistent = true;
      RandomizedDelaySec = "15m";
    };
  };

  systemd.services.nas-replicate-hetzner-matrix = {
    description = "Pull hetzner-matrix (mindroom) backups over SSH";
    restartIfChanged = false;
    wants = [
      "network-online.target"
      "zfs.target"
    ];
    after = [
      "network-online.target"
      "zfs.target"
    ];
    unitConfig = {
      ConditionPathExists = hetznerMatrixReplicationKey;
      OnFailure = [ "nas-health-alert@%n.service" ];
    };
    path = replicationPath;
    script = ''
      set -euo pipefail

      zfs list tank/backups/hetzner-matrix >/dev/null
      ${remoteQuota "hetzner-matrix" hetznerMatrixReplicationKey "root@${hetznerMatrixHost}"}

      # zroot/tuwunel is the Matrix RocksDB; zroot/var holds the mautrix
      # bridge state and secrets under /var/lib. The rest of zroot (root,
      # nix, home) is rebuildable from this repo.
      for dataset in tuwunel var; do
        syncoid ${mkSyncoidCommonArgs} \
          --sshkey=${hetznerMatrixReplicationKey} \
          --sshport=22 \
          --sshoption=BatchMode=yes \
          --sshoption=ConnectTimeout=10 \
          --sshoption=ServerAliveInterval=30 \
          --sshoption=ServerAliveCountMax=3 \
          root@${hetznerMatrixHost}:zroot/"$dataset" tank/backups/hetzner-matrix/"$dataset"
      done
    '';
    serviceConfig = {
      Type = "oneshot";
      User = "root";
      TimeoutStartSec = "infinity";
    };
  };

  systemd.timers.nas-replicate-hetzner-matrix = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 00:55:00";
      Persistent = true;
      RandomizedDelaySec = "15m";
    };
  };

  systemd.services.nas-replicate-hetzner-saas = {
    description = "Replicate hetzner-saas zroot/var over SSH";
    restartIfChanged = false;
    wants = [
      "network-online.target"
      "zfs.target"
    ];
    after = [
      "network-online.target"
      "zfs.target"
    ];
    unitConfig = {
      ConditionPathExists = hetznerSaasKey;
      OnFailure = [ "nas-health-alert@%n.service" ];
    };
    path = replicationPath;
    script = ''
      set -euo pipefail

      zfs list tank/backups/hetzner-saas >/dev/null
      ${remoteQuota "hetzner-saas" hetznerSaasKey "root@${hetznerSaasHost}"}

      # zroot/var carries everything that matters on this host: the k3s
      # server state (sqlite DB, join token, TLS, manifests) under
      # /var/lib/rancher plus the mindroom-saas hcloud token. /etc/rancher
      # is regenerated by k3s on start; the rest of zroot is rebuildable
      # from this repo. Customer PVC data lives on Hetzner Cloud Volumes
      # via the hcloud CSI and is NOT inside this dataset.
      syncoid ${mkSyncoidCommonArgs} \
        --sshkey=${hetznerSaasKey} \
        --sshport=22 \
        --sshoption=BatchMode=yes \
        --sshoption=ConnectTimeout=10 \
        --sshoption=ServerAliveInterval=30 \
        --sshoption=ServerAliveCountMax=3 \
        root@${hetznerSaasHost}:zroot/var tank/backups/hetzner-saas/var
    '';
    serviceConfig = {
      Type = "oneshot";
      User = "root";
      TimeoutStartSec = "infinity";
    };
  };

  systemd.timers.nas-replicate-hetzner-saas = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 01:05:00";
      Persistent = true;
      RandomizedDelaySec = "15m";
    };
  };

  systemd.services.nas-replicate-pc = mkPullService "pc" pullSources.pc;
  systemd.services.nas-replicate-nuc = mkPullService "nuc" pullSources.nuc;
  systemd.services.nas-replicate-hp = mkPullService "hp" pullSources.hp;
  systemd.services.nas-replicate-pi4 = mkPullService "pi4" pullSources.pi4;

  systemd.timers.nas-replicate-pc = mkPullTimer pullSources.pc;
  systemd.timers.nas-replicate-nuc = mkPullTimer pullSources.nuc;
  systemd.timers.nas-replicate-hp = mkPullTimer pullSources.hp;
  systemd.timers.nas-replicate-pi4 = mkPullTimer pullSources.pi4;

  # The pi4 serves Tang and pushes the ssd/tank/backups keys after a NAS
  # boot, and it is Wi-Fi only. Alert within the hour when it drops off the
  # LAN instead of finding out at the next reboot or nightly pull.
  systemd.services.nas-pi4-reachability = {
    description = "Check that the pi4 answers ping";
    restartIfChanged = false;
    unitConfig.OnFailure = [ "nas-health-alert@%n.service" ];
    serviceConfig = {
      Type = "oneshot";
      # First reply wins; allow 60 s so a single lost packet is no alert.
      ExecStart = "${pkgs.iputils}/bin/ping -q -c 1 -w 60 ${pullSources.pi4.addr}";
    };
  };

  systemd.timers.nas-pi4-reachability = {
    wantedBy = [ "timers.target" ];
    timerConfig.OnCalendar = "hourly";
  };

  systemd.services.nas-replication-watchdog = {
    description = "Check NAS replication snapshot freshness";
    restartIfChanged = false;
    wants = [ "zfs.target" ];
    after = [ "zfs.target" ];
    unitConfig.OnFailure = [ "nas-health-alert@%n.service" ];
    path = replicationPath;
    script = ''
      exec ${replicationWatchdog}
    '';
    serviceConfig = {
      Type = "oneshot";
      User = "root";
    };
  };

  systemd.timers.nas-replication-watchdog = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "hourly";
      Persistent = true;
      RandomizedDelaySec = "10m";
    };
  };
}
