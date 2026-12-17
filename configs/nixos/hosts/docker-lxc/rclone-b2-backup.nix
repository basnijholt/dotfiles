# Rclone backup to Backblaze B2 with client-side encryption
# The NAS starts it nightly (nas-b2-backup.timer) after checking the mirror.
# A manual start bypasses the NAS checks, but still runs the guest volumes
# preflight when enabled: systemctl start rclone-b2-backup.service
# Check logs: journalctl -u rclone-b2-backup -f
{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.local.dockerB2Backup;
  mirror = "/mnt/tank/backups/ssd/docker/volumes";
  preflight = pkgs.writeShellApplication {
    name = "docker-b2-volumes-preflight";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.util-linux
    ];
    text = (import ../../optional/docker-storage-checks.nix) + ''
      check_mount ${mirror} tank/backups/ssd/docker/volumes zfs ro >/dev/null
      check_metadata ${mirror}
    '';
  };
in

{
  options.local.dockerB2Backup.includeVolumes = lib.mkOption {
    type = lib.types.bool;
    default = config.local.dockerStorage.enable;
    description = "Sync the verified read-only Docker volume mirror to encrypted B2.";
  };

  config = {
    # Also called by the NAS watchdog, in this guest's mount namespace.
    environment.systemPackages = lib.optional cfg.includeVolumes preflight;
    systemd.services.rclone-b2-backup = {
      description = "Rclone backup to Backblaze B2 (encrypted)";
      unitConfig.ConditionPathExists = "/home/basnijholt/.config/rclone/rclone.conf";
      path = [ pkgs.rclone ];
      script = ''
        ${lib.optionalString cfg.includeVolumes ''
          set -euo pipefail
          ${lib.getExe preflight}

        ''}# Intentionally sync from the NAS backup mirror, not the live mounts
        # (/opt/stacks and /mnt/data). The live Docker trees change while rclone
        # scans/uploads them; the replicated mirror is the stable source for B2.
        rclone sync /mnt/tank/backups/ssd/docker/stacks b2-encrypted:/stacks \
          --config /home/basnijholt/.config/rclone/rclone.conf \
          --verbose \
          --stats 1m \
          --stats-one-line \
          --transfers 4 \
          --fast-list

        rclone sync /mnt/tank/backups/ssd/docker/data b2-encrypted:/data \
          --config /home/basnijholt/.config/rclone/rclone.conf \
          --verbose \
          --stats 1m \
          --stats-one-line \
          --transfers 4 \
          --fast-list
      ''
      + lib.optionalString cfg.includeVolumes ''

        # Secondary crash-consistent file backup, not exact POSIX or DB-consistent recovery.
        # Stacks and data can take hours; recheck before syncing volumes.
        ${lib.getExe preflight}
        rclone sync ${mirror} b2-encrypted:/volumes \
          --config /home/basnijholt/.config/rclone/rclone.conf \
          --verbose \
          --stats 1m \
          --stats-one-line \
          --transfers 4 \
          --fast-list \
          --links \
          --exclude '/backingFsBlockDev'
      '';
      postStart = ''
        ${pkgs.coreutils}/bin/date +%s > /var/lib/rclone-b2-backup/last-success-epoch
      '';
      serviceConfig = {
        Type = "oneshot";
        TimeoutStartSec = "infinity";
        StateDirectory = "rclone-b2-backup";
      };
    };
  };
}
