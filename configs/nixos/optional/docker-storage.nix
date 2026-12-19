{ config, lib, pkgs, ... }:

let
  cfg = config.services.dockerStorage;
  docker = config.virtualisation.docker;
  root = "/var/lib/docker";
  volumes = "${root}/volumes";
  physical = !config.boot.isContainer;
  dataset = lib.mkOption { type = lib.types.strMatching "[a-zA-Z][a-zA-Z0-9_.:-]*(/[a-zA-Z0-9_.:-]+)+"; };
  mount = device: { inherit device; fsType = "zfs"; options = [ "nofail" ]; };
in
{
  options.services.dockerStorage = {
    enable = lib.mkEnableOption "separate ZFS filesystems for Docker runtime and volumes";
    runtime = dataset;
    volumes = dataset;
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.runtime != cfg.volumes;
        message = "Docker runtime and volumes need distinct ZFS datasets.";
      }
      {
        assertion = lib.elem docker.storageDriver [ null "overlay2" ] && !lib.hasInfix "--config-file" docker.extraOptions;
        message = "Docker storage requires overlay2 and the NixOS-managed daemon configuration.";
      }
    ];
    virtualisation.docker = {
      enable = true;
      daemon.settings = {
        storage-driver = "overlay2";
        data-root = root;
        features.containerd-snapshotter = false;
        userns-remap = "";
      };
    };
    fileSystems = lib.mkIf physical {
      "${root}" = mount cfg.runtime;
      "${volumes}" = mount cfg.volumes;
    };

    systemd.services.docker = {
      unitConfig.RequiresMountsFor = lib.mkIf physical [ root volumes ];
      path = [ pkgs.util-linux pkgs.gawk ];
      preStart = ''
        check_mount() {
          local id source type vfs fs
          read -r id source type vfs fs <<< "$(findmnt --nocanonicalize -rn -M "$1" -o ID,SOURCE,FSTYPE,VFS-OPTIONS,FS-OPTIONS)"
          # An exact mountinfo entry can be hidden by a mount over its parent.
          [[ ! -L "$1" && "$source $type" == "$2 zfs" && ,$vfs, == *,rw,* && ,$fs, == *,rw,* &&
             "$id" == "$(awk '$1 == "mnt_id:" { print $2 }' /proc/self/fdinfo/3 3<"$1")" ]] ||
            { echo "Docker needs visible writable ZFS mount $2 at $1" >&2; exit 1; }
        }
        check_mount ${root} ${lib.escapeShellArg cfg.runtime}
        check_mount ${volumes} ${lib.escapeShellArg cfg.volumes}
        db=${volumes}/metadata.db
        [[ ! -L "$db" && -f "$db" && -s "$db" ]] || { echo "Missing Docker volume metadata: $db" >&2; exit 1; }
      '';
    };
  };
}
