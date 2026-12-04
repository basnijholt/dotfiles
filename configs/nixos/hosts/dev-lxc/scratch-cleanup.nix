# Keep this out of default.nix, which docker-lxc also imports.
{ lib, pkgs, ... }:

{
  # Container boot skips boot.devShmSize. Resize the existing tmpfs before user services.
  # An absolute 2 GiB leaves 10 GiB of the Incus limit for T3 Code and test workers.
  # A failed resize is non-fatal; reboot retries on an empty tmpfs.
  systemd.services.dev-lxc-shm-limit = rec {
    description = "Cap dev-lxc shared memory at 2 GiB";
    wantedBy = [ "sysinit.target" ];
    after = [ "local-fs.target" ];
    before = wantedBy ++ conflicts;
    conflicts = [ "shutdown.target" ];
    unitConfig.DefaultDependencies = false;
    serviceConfig.Type = "oneshot";
    serviceConfig.RemainAfterExit = true;
    serviceConfig.ExecStart = "-${lib.getExe' pkgs.util-linux "mount"} -t tmpfs -o remount,nosuid,nodev,size=2G tmpfs /dev/shm";
  };

  systemd.tmpfiles.settings."10-dev-lxc-scratch" = {
    "/tmp".e.age = "1d";
    "/home/basnijholt/.local/share/Trash/files".e.age = "1d";
    "/home/basnijholt/.local/share/Trash/info".e.age = "1d";
  };
}
