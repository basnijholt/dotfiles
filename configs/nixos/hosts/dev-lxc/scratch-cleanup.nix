# Keep this out of default.nix, which docker-lxc also imports.
{ lib, pkgs, ... }:

{
  # Container boot skips boot.devShmSize. Overmount the Incus tmpfs before user
  # services: its host-owned superblock cannot be remounted from our user namespace.
  # An absolute 2 GiB leaves 10 GiB of the Incus limit for T3 Code and test workers.
  # A failed mount is non-fatal; reboot retries.
  systemd.services.dev-lxc-shm-limit = rec {
    description = "Cap dev-lxc shared memory at 2 GiB";
    wantedBy = [ "sysinit.target" ];
    after = [ "local-fs.target" ];
    before = wantedBy ++ conflicts;
    conflicts = [ "shutdown.target" ];
    unitConfig.DefaultDependencies = false;
    serviceConfig.Type = "oneshot";
    serviceConfig.RemainAfterExit = true;
    serviceConfig.ExecStart = "-${lib.getExe' pkgs.util-linux "mount"} -t tmpfs -o nosuid,nodev,mode=1777,size=2G tmpfs /dev/shm";
  };

  systemd.tmpfiles.settings."10-dev-lxc-scratch" = {
    "/tmp".e.age = "1d";
    "/home/basnijholt/.local/share/Trash/files".e.age = "1d";
    "/home/basnijholt/.local/share/Trash/info".e.age = "1d";
  };
}
