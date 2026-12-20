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
        check_mount() {
          local id source type vfs fs
          read -r id source type vfs fs <<< "$(findmnt --nocanonicalize -rn -M "$1" -o ID,SOURCE,FSTYPE,VFS-OPTIONS,FS-OPTIONS)"
          # A mount over the parent can hide an otherwise valid mountinfo entry.
          [[ ! -L "$1" && "$source $type" == "$2 zfs" && ,$vfs, == *,rw,* && ,$fs, == *,rw,* &&
             "$id" == "$(awk '$1 == "mnt_id:" { print $2 }' /proc/self/fdinfo/3 3<"$1")" ]] ||
            { echo "Docker needs visible writable ZFS mount $2 at $1" >&2; exit 1; }
        }
        check_mount /var/lib/docker ssd/scratch/docker
        check_mount /var/lib/docker/volumes ssd/docker/volumes
        db=/var/lib/docker/volumes/metadata.db
        [[ ! -L "$db" && -f "$db" && -s "$db" ]] || { echo "Missing Docker volume metadata: $db" >&2; exit 1; }
      '';
    };
  };
}
