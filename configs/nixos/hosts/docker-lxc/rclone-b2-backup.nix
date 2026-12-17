# Rclone backup to Backblaze B2 with client-side encryption
# The NAS starts it nightly (nas-b2-backup.timer) if the mirror it reads
# is fully mounted. A manual start skips the NAS checks:
#   sudo systemctl start rclone-b2-backup
# Check logs: journalctl -u rclone-b2-backup -f
{ config, lib, pkgs, ... }:

{
  systemd.services.rclone-b2-backup = {
    description = "Rclone backup to Backblaze B2 (encrypted)";
    unitConfig.ConditionPathExists = "/home/basnijholt/.config/rclone/rclone.conf";
    path = [ pkgs.rclone ];
    script = ''
      # Intentionally sync from the NAS backup mirror, not the live mounts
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
    '' + lib.optionalString config.services.dockerStorage.enable ''
      mirror=/mnt/tank/backups/ssd/docker/volumes
      read -r id source type vfs fs <<< "$(${pkgs.util-linux}/bin/findmnt --nocanonicalize -rn -M "$mirror" -o ID,SOURCE,FSTYPE,VFS-OPTIONS,FS-OPTIONS)"
      db=$mirror/metadata.db
      [[ ! -L "$mirror" && "$source $type" == "tank/backups/ssd/docker/volumes zfs" && ,$vfs,$fs, == *,ro,* &&
         "$id" == "$(${pkgs.gawk}/bin/awk '$1 == "mnt_id:" { print $2 }' /proc/self/fdinfo/3 3<"$mirror")" &&
         ! -L "$db" && -f "$db" && -s "$db" ]] || { echo "Missing safe Docker volume mirror: $mirror" >&2; exit 1; }
      rclone sync "$mirror" b2-encrypted:/volumes --links --exclude '/backingFsBlockDev' \
        --config /home/basnijholt/.config/rclone/rclone.conf --verbose --stats 1m --stats-one-line --transfers 4 --fast-list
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
