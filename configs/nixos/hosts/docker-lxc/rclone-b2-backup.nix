# Rclone backup to Backblaze B2 with client-side encryption
# The NAS starts it nightly (nas-b2-backup.timer) if the mirror it reads
# is fully mounted. A manual start skips the NAS checks:
#   sudo systemctl start rclone-b2-backup
# Check logs: journalctl -u rclone-b2-backup -f
{ config, lib, pkgs, ... }:

let
  split = config.local.dockerStorageSplit;
  rcloneConfig = "/home/basnijholt/.config/rclone/rclone.conf";
  rcloneOptions = ''
    --config ${rcloneConfig} \
      --verbose \
      --stats 1m \
      --stats-one-line \
      --transfers 4 \
      --fast-list'';
in
{
  systemd.services.rclone-b2-backup = {
    description = "Rclone backup to Backblaze B2 (encrypted)";
    unitConfig.ConditionPathExists = rcloneConfig;
    path = [ pkgs.rclone ] ++ lib.optionals split [ pkgs.util-linux pkgs.gawk ];
    script = ''
      # Intentionally sync from the NAS backup mirror, not the live mounts
      # (/opt/stacks and /mnt/data). The live Docker trees change while rclone
      # scans/uploads them; the replicated mirror is the stable source for B2.
      rclone sync /mnt/tank/backups/ssd/docker/stacks b2-encrypted:/stacks \
        ${rcloneOptions}

      rclone sync /mnt/tank/backups/ssd/docker/data b2-encrypted:/data \
        ${rcloneOptions}
    '' + lib.optionalString split ''
      source ${./storage-checks.sh}
      mirror=/mnt/tank/backups/ssd/docker/volumes
      require_zfs_mount "$mirror" tank/backups/ssd/docker/volumes ro
      require_docker_metadata "$mirror"
      rclone sync "$mirror" b2-encrypted:/volumes --links --exclude '/backingFsBlockDev' \
        ${rcloneOptions}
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
}
