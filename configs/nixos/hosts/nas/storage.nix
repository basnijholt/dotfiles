{
  config,
  lib,
  pkgs,
  ...
}:

let
  unlockEncryptedDatasets = pkgs.writeShellScriptBin "zfs-unlock-encrypted-datasets" ''
    set -euo pipefail

    encrypted_roots_and_keylocations="$(
      ${pkgs.zfs}/bin/zfs list -H -o name,encryptionroot,keystatus,keylocation -t filesystem,volume |
        ${pkgs.gawk}/bin/awk '$2 == $1 && $3 == "unavailable" { print $1 "\t" $4 }'
    )"

    if [ -z "$encrypted_roots_and_keylocations" ]; then
      echo "No unavailable encrypted ZFS roots found"
      exit 0
    fi

    while IFS="$(printf '\t')" read -r dataset keylocation; do
      if [ "$keylocation" != "prompt" ]; then
        echo "Skipping $dataset: keylocation=$keylocation"
        continue
      fi

      status="$(${pkgs.zfs}/bin/zfs get -H -o value keystatus "$dataset")"
      if [ "$status" = "unavailable" ]; then
        # Read the passphrase from the terminal instead of the dataset list.
        # One wrong passphrase must not abort unlocking the remaining datasets.
        ${pkgs.zfs}/bin/zfs load-key "$dataset" </dev/tty || echo "WARNING: could not load key for $dataset; skipping" >&2
      fi
    done <<< "$encrypted_roots_and_keylocations"

    ${pkgs.zfs}/bin/zfs mount -a >/dev/null 2>&1 || true
  '';
in
{
  boot.zfs = {
    devNodes = "/dev/disk/by-id";
    extraPools = [
      "ssd"
      "tank"
    ];
    forceImportRoot = lib.mkForce false;
    requestEncryptionCredentials = lib.mkForce false;
  };

  # 2026-07-05 outage: the Samsung 990 EVO Plus mirror leg on the ssd pool
  # produced PCIe AER replay-timeout storms under scrub/replication load, which
  # stalled ZFS transaction commits. Disable PCIe ASPM and NVMe APST so the
  # drive/link stay out of the low-power states that trigger this failure mode.
  boot.kernelParams = [
    "pcie_aspm=off"
    "nvme_core.default_ps_max_latency_us=0"
  ];

  zramSwap = {
    enable = true;
    memoryPercent = 25;
  };

  # Cap the ZFS ARC at 12 GiB (default is ~50% of RAM, ~31 GiB here). This host
  # has 64 GiB, no ECC, and a history of OOM under heavy container load, so we
  # trade cache for predictable headroom for the Incus workloads. At 16 GiB the
  # steady state (docker ~26 GiB + full zram swap + ~13 GiB slab) left ~10 GiB
  # available, so any dev-lxc job tripped the 12%-available Uptime-Kuma alert.
  boot.extraModprobeConfig = ''
    options zfs zfs_arc_max=12884901888
  '';

  services.zfs.autoScrub = {
    enable = true;
    pools = [
      "ssd"
      "tank"
    ];
    # Monthly, not weekly: a tank scrub takes ~2d7h, so a weekly schedule kept
    # the array under full seek load roughly a third of the time and pushed
    # drive temps from ~51C to 60C, the Ultrastar spec ceiling.
    interval = "*-*-01 03:00:00";
  };

  services.sanoid = {
    templates.nas-default = {
      autosnap = true;
      autoprune = true;
      frequent_period = 10;
      frequently = 12;
      hourly = 48;
      daily = 31;
      weekly = 52;
      monthly = 1;
    };
    # Replication targets under tank/backups: never snapshot here, but prune
    # the autosnap_ snapshots that replication delivers — otherwise the
    # mirrors accumulate every source snapshot forever. Every source
    # delivers sanoid-named autosnap_* snapshots, so this policy covers all
    # mirrors; the push jobs additionally trim targets to the source's
    # snapshot set with --delete-target-snapshots. The LAN pull jobs and
    # hetzner-matrix's do not, so their sources can trim local history while
    # this mirror keeps the longer history (pc's is capped below). Retention here is a
    # superset of every source policy (nas-default above, zfs-default
    # elsewhere), so a target never keeps less history than its source
    # intends. Sanoid only prunes snapshots it named itself; syncoid sync
    # snaps and foreign-named snapshots (legacy zfs-auto-snap_*,
    # TrueNAS-era) are untouched.
    templates.nas-backup-prune = {
      autosnap = false;
      autoprune = true;
      frequently = 12;
      hourly = 48;
      daily = 31;
      weekly = 52;
      monthly = 12;
    };
    datasets = {
      tank = {
        useTemplate = [ "nas-default" ];
        recursive = true;
      };
      # Irreplaceable low-churn datasets: extend monthly retention so local
      # restore points reach ~2 years back (the template's weekly=52 caps
      # history at ~1 year). Near-free for data that barely changes.
      "tank/photos" = {
        useTemplate = [ "nas-default" ];
        recursive = true;
        monthly = 24;
      };
      "tank/syncthing" = {
        useTemplate = [ "nas-default" ];
        recursive = true;
        monthly = 24;
      };
      "tank/backups" = {
        useTemplate = [ "nas-backup-prune" ];
        recursive = true;
      };
      # pc's agent churn makes long-lived snapshots pin hundreds of GB
      # (one zroot/var monthly alone held 580G), and this mirror filled tank
      # on 2026-12-16. Keep the 31-day daily window and only as many weeklies
      # and monthlies as pc itself keeps (hosts/pc/storage.nix).
      "tank/backups/pc" = {
        useTemplate = [ "nas-backup-prune" ];
        recursive = true;
        weekly = 1;
        monthly = 1;
      };
      # zfs-encrypt-migrate's stage: a snapshot taken on a staged copy makes
      # its next incremental receive fail, and pruning there would drop
      # snapshots the old copies keep for verification.
      "tank/stage" = {
        autosnap = false;
        autoprune = false;
        recursive = true;
      };
      ssd = {
        useTemplate = [ "nas-default" ];
        recursive = "zfs";
      };
      # The tank mirror keeps history; three dailies give the NUC a common
      # replication base through one missed run.
      "ssd/incus/containers/dev-lxc" = {
        useTemplate = [ "nas-default" ];
        autosnap = false; # taken by ssd's recursion
        frequently = 0;
        hourly = 0;
        daily = 3;
        weekly = 0;
        monthly = 0;
      };
    };
  };

  # Alert on Sanoid failures without waiting for the autosnap freshness check.
  systemd.services.sanoid = {
    # Let the current run finish; the next 10-minute timer run uses the new unit.
    restartIfChanged = false;
    unitConfig.OnFailure = [ "nas-health-alert@%n.service" ];
    serviceConfig = {
      Type = "oneshot";
      # Snapshotting and pruning can take tens of minutes during scrubs or
      # resilvers. Keep the oneshot unbounded; if it hangs, the watchdog
      # alerts when autosnaps go stale.
      TimeoutStartSec = "infinity";
      # OpenZFS cannot resolve systemd's transient sanoid account for `zfs
      # allow`, so the generated DynamicUser service cannot prune snapshots.
      DynamicUser = lib.mkForce false;
      User = lib.mkForce "root";
      Group = lib.mkForce "root";
      ExecStartPre = lib.mkForce [ ];
      ExecStopPost = lib.mkForce [ ];
      # Take snapshots without the lock so a long send cannot starve either
      # pool of autosnaps. Lock pruning to protect snapshots needed by sends.
      ExecStart = lib.mkForce [
        "${config.services.sanoid.package}/bin/sanoid --take-snapshots --configdir /etc/sanoid"
        "${pkgs.util-linux}/bin/flock --nonblock --conflict-exit-code 0 /run/lock/nas-ssd-replication.lock ${config.services.sanoid.package}/bin/sanoid --prune-snapshots --configdir /etc/sanoid"
      ];
    };
  };

  environment.systemPackages = with pkgs; [
    # Read-only surface scans of a failing member: unlike smartctl -t long,
    # which stops at the first uncorrectable sector, ddrescue maps every bad
    # extent in one pass and keeps a resumable mapfile.
    ddrescue
    hdparm
    lzop
    mbuffer
    nvme-cli
    smartmontools
    unlockEncryptedDatasets
    zfs
  ];
}
