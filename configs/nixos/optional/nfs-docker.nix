# NFS mounts for Docker hosts running compose-farm services
# NAS: nas.local
#
# See: https://github.com/basnijholt/compose-farm/blob/main/docs/truenas-nested-nfs.md
#
# - nofail: Don't block boot if NAS is down
# - bg: Retry in background if mount fails at boot
# - wait-online@br0: Don't try nas before the wired bridge has IPv4,
#   otherwise the request can leave over Wi-Fi and be denied by the NFS export ACLs.
# - soft: Return errors instead of hanging when NAS unreachable
# - NFSv4 handles reconnection automatically when NAS comes back
{
  config,
  lib,
  pkgs,
  ...
}:

let
  # systemctl maps each path to its .mount unit.
  nfsMountPoints = lib.mapAttrsToList (_: fs: fs.mountPoint) (
    lib.filterAttrs (_: fs: fs.fsType == "nfs") config.fileSystems
  );
  nfsOptions = [
    "nfsvers=4"
    "nofail"
    "bg"
    "soft"
    "timeo=50"
    "_netdev"
    "x-systemd.requires=systemd-networkd-wait-online@br0.service"
    "x-systemd.after=systemd-networkd-wait-online@br0.service"
  ];
in
{
  fileSystems."/opt/stacks" = {
    device = "nas.local:/mnt/ssd/docker/stacks";
    fsType = "nfs";
    options = nfsOptions;
  };

  fileSystems."/mnt/data" = {
    device = "nas.local:/mnt/ssd/docker/data";
    fsType = "nfs";
    options = nfsOptions;
  };

  fileSystems."/mnt/tank/media" = {
    device = "nas.local:/mnt/tank/media";
    fsType = "nfs";
    options = nfsOptions;
  };

  fileSystems."/mnt/tank/raw" = lib.mkIf (config.networking.hostName == "pc") {
    device = "nas.local:/mnt/tank/raw";
    fsType = "nfs";
    options = nfsOptions ++ [
      "ro"
      "nosuid"
      "nodev"
      "noexec"
    ];
  };

  fileSystems."/mnt/tank/youtube" = {
    device = "nas.local:/mnt/tank/youtube";
    fsType = "nfs";
    options = nfsOptions;
  };

  fileSystems."/mnt/tank/photos-export" = {
    device = "nas.local:/mnt/tank/photos-export";
    fsType = "nfs";
    options = nfsOptions;
  };

  fileSystems."/mnt/tank/syncthing" = {
    device = "nas.local:/mnt/tank/syncthing";
    fsType = "nfs";
    options = nfsOptions;
  };

  fileSystems."/mnt/tank/frigate" = {
    device = "nas.local:/mnt/tank/frigate";
    fsType = "nfs";
    options = nfsOptions;
  };

  # Docker restores containers before Compose runs. A bind made before NFS
  # arrives keeps pointing at the local directory even after the mount succeeds.
  # Fail fast so boot can continue while nfs-mounts-retry brings the NAS back.
  systemd.services.docker = {
    preStart = lib.mkBefore ''
      for mount in /mnt/data /opt/stacks; do
        if ! ${pkgs.util-linux}/bin/findmnt --nocanonicalize -t nfs,nfs4 -M "$mount" >/dev/null; then
          echo "Waiting for NFS mount $mount before starting Docker" >&2
          exit 1
        fi
      done
    '';
    serviceConfig = {
      Restart = "on-failure";
      RestartSec = 30;
    };
    startLimitIntervalSec = 0;
  };

  # A mount unit tries once, and bg only retries after a timeout, not an error
  # like "Network is unreachable". On 2026-09-30 pc booted into a race with
  # tailscaled's route setup, every NFS mount failed, and its containers ran on
  # empty local directories for hours. Keep starting the mounts until they're up.
  #
  # Start the mounts themselves: remote-fs.target only wants them, so starting it
  # succeeds while they fail. On 2026-10-26 this unit exited 0 during a 505 s DHCP
  # stall and pc's mounts stayed down until started by hand. Not a oneshot, so
  # multi-user.target doesn't wait on a mount that hangs while nas is away.
  systemd.services.nfs-mounts-retry = {
    description = "Retry NFS mounts that failed";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      Type = "simple";
      ExecStart = "/run/current-system/systemd/bin/systemctl start ${lib.concatStringsSep " " nfsMountPoints}";
      Restart = "on-failure";
      RestartSec = 30;
    };
    startLimitIntervalSec = 0; # Retry for as long as it takes
  };
}
