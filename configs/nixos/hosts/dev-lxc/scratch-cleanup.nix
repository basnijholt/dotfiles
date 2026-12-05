# Keep this out of default.nix, which docker-lxc also imports.
{ lib, pkgs, ... }:

{
  # Do not let activation remount /dev/shm with the default size.
  boot.specialFileSystems."/dev/shm".enable = false;

  # Mount a fresh tmpfs at boot because the host-owned Incus mount cannot be remounted.
  systemd.services.dev-lxc-shm-limit = rec {
    description = "Cap dev-lxc shared memory at 2 GiB";
    wantedBy = [ "sysinit.target" ];
    after = [ "local-fs.target" ];
    before = wantedBy ++ conflicts;
    conflicts = [ "shutdown.target" ];
    unitConfig.DefaultDependencies = false;
    # Do not hide live shared memory or stack mounts on a configuration switch.
    restartIfChanged = false;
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
