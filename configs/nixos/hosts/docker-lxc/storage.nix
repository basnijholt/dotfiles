{ config, lib, pkgs, ... }:

let
  docker = config.virtualisation.docker;
in
{
  options.local.dockerStorageSplit = lib.mkEnableOption "use the NAS Docker runtime and volume disks";

  config = lib.mkIf config.local.dockerStorageSplit {
    assertions = [
      {
        assertion = lib.elem docker.storageDriver [ null "overlay2" ] && !lib.hasInfix "--config-file" docker.extraOptions;
        message = "Docker storage requires overlay2 and the NixOS-managed daemon configuration.";
      }
    ];
    virtualisation.docker = {
      enable = true;
      daemon.settings = {
        storage-driver = "overlay2";
        data-root = "/var/lib/docker";
        features.containerd-snapshotter = false;
        userns-remap = "";
      };
    };

    # Incus supplies both disks. Never let Docker initialize a missing mount.
    systemd.services.docker = {
      path = [ pkgs.util-linux pkgs.gawk ];
      preStart = ''
        source ${./storage-checks.sh}
        require_zfs_mount /var/lib/docker ssd/scratch/docker rw
        require_zfs_mount /var/lib/docker/volumes ssd/docker/volumes rw
        require_docker_metadata /var/lib/docker/volumes
      '';
    };
  };
}
