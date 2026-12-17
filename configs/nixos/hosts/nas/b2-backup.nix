{ config, lib, pkgs, ... }:

let
  split = config.local.nasDockerStorageSplit;
in
{
  # The docker instance's rclone sync copies this mirror to B2. A mirror
  # dataset that is not mounted shows up there as an empty or missing
  # directory, and the sync would delete its files from B2. Only the NAS
  # sees every mirror dataset, so it checks them and then starts the sync.
  systemd.services.nas-b2-backup = {
    description = "Start the B2 backup if the docker mirror is mounted";
    restartIfChanged = false;
    unitConfig.OnFailure = [ "nas-health-alert@%n.service" ];
    path = [
      config.boot.zfs.package
      pkgs.gawk
    ];
    script = ''
      set -o pipefail
      unmounted=$(zfs list -H -o name,canmount,mounted,mountpoint -r tank/backups/ssd/docker |
        awk -F'\t' '$2 == "on" && $3 != "yes" && $4 != "legacy" && $4 != "none" { print $1 }') ||
        unmounted="tank/backups/ssd/docker (zfs list failed)"
      if [ -n "$unmounted" ]; then
        # A retired dataset that can no longer mount keeps this failing
        # until it gets canmount=noauto or is destroyed.
        echo "not syncing to B2; not mounted:"
        echo "$unmounted"
        exit 1
      fi
      ${lib.optionalString (split.enable && split.guestIntegration) ''
        mirror=tank/backups/ssd/docker/volumes
        if [ "$(zfs get -H -o value mounted,readonly "$mirror")" != $'yes\non' ] ||
           ! snapshots=$(zfs list -H -t snapshot -o name -d 1 "$mirror") || [ -z "$snapshots" ]; then
          echo "not syncing to B2; $mirror must be mounted read-only and have a snapshot"
          exit 1
        fi
      ''}${config.virtualisation.incus.package}/bin/incus exec docker -- \
        /run/current-system/sw/bin/systemctl start rclone-b2-backup.service
    '';
    serviceConfig.Type = "oneshot";
  };

  # No Persistent: a catch-up run at boot would race the key and the
  # instance's startup. A missed night shows up in the B2 watchdog.
  systemd.timers.nas-b2-backup = {
    wantedBy = [ "timers.target" ];
    timerConfig.OnCalendar = "*-*-* 04:00:00";
  };
}
