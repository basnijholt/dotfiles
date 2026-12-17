{
  config,
  lib,
  pkgs,
  utils,
  ...
}:

let
  inherit (lib) mkOption types;
  cfg = config.local.dockerStorage;
  docker = config.virtualisation.docker;
  volumesPath = "${cfg.dataRoot}/volumes";
  guardUnit = "docker-storage-guard.service";
  mountOptions = {
    mount = mkOption {
      default = null;
      type = types.nullOr (
        types.submodule {
          options = {
            device = mkOption { type = types.nonEmptyStr; };
            fsType = mkOption { type = types.nonEmptyStr; };
            options = mkOption {
              type = types.listOf types.str;
              default = [ ];
            };
          };
        }
      );
      description = "Optional declarative mount; null leaves mounting to the host or guest manager.";
    };
    expectedSource = mkOption {
      type = types.nullOr types.nonEmptyStr;
      default = null;
      description = "Expected mounted device or dataset (defaults to the device for non-bind mounts).";
    };
    expectedFsType = mkOption {
      type = types.nullOr types.nonEmptyStr;
      default = null;
      description = "Expected mounted filesystem type (defaults to the type for non-bind mounts).";
    };
  };
  mounts = lib.filterAttrs (_: m: m != null) {
    "${cfg.dataRoot}" = cfg.runtime.mount;
    "${volumesPath}" = cfg.volumes.mount;
  };
  mountUnits = lib.mapAttrsToList (path: _: "${utils.escapeSystemdPath path}.mount") mounts;
  mountDefaults =
    mount:
    lib.mkIf
      (
        mount != null
        && !lib.any (o: lib.elem o mount.options) [
          "bind"
          "rbind"
        ]
      )
      {
        expectedSource = lib.mkDefault mount.device;
        expectedFsType = lib.mkDefault mount.fsType;
      };
  configuredSource =
    side:
    if side.expectedSource != null then
      side.expectedSource
    else if side.mount != null then
      side.mount.device
    else
      null;
  runtimeSource = configuredSource cfg.runtime;
  volumesSource = configuredSource cfg.volumes;
  checkArgs =
    path: mount:
    lib.escapeShellArgs (
      [ path ]
      ++ map (v: if v == null then "" else v) [
        mount.expectedSource
        mount.expectedFsType
      ]
    );
  guard = pkgs.writeShellApplication {
    name = "docker-storage-guard";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.util-linux
    ];
    text = (import ./docker-storage-checks.nix) + ''
      runtime_id=$(check_mount ${checkArgs cfg.dataRoot cfg.runtime} rw)
      volumes_id=$(check_mount ${checkArgs volumesPath cfg.volumes} rw)
      ${
        if cfg.requireDistinctFilesystems then
          ''
            parent_id=$(findmnt -rn -T "$(dirname -- ${lib.escapeShellArg cfg.dataRoot})" -o MAJ:MIN) &&
              [[ "$parent_id" =~ ^[0-9]+:[0-9]+$ ]] ||
              storage_error "could not identify the filesystem above the Docker data root"
            [[ "$parent_id" != "$runtime_id" && "$parent_id" != "$volumes_id" && "$runtime_id" != "$volumes_id" ]] ||
              storage_error "parent, runtime and volumes must be distinct filesystems"
          ''
        else
          ''
            : "$runtime_id" "$volumes_id"
          ''
      }
      ${lib.optionalString (!cfg.allowEmptyVolumes) ''
        check_metadata ${lib.escapeShellArg volumesPath}
      ''}
    '';
  };
  gated = {
    requires = [ guardUnit ];
    after = [ guardUnit ];
  };
in
{
  options.local.dockerStorage = {
    enable = lib.mkEnableOption "separate classic rootful Docker runtime and volume filesystems";
    dataRoot = mkOption {
      type = types.str;
      default = "/var/lib/docker";
      description = "Absolute Docker data-root mountpoint; volumes are mounted immediately below it.";
    };
    allowEmptyVolumes = lib.mkEnableOption "starting Docker without an existing non-empty volumes/metadata.db";
    requireDistinctFilesystems = mkOption {
      type = types.bool;
      default = true;
      description = "Require the parent, runtime and volumes to have distinct filesystem device numbers.";
    };
    runtime = mountOptions;
    volumes = mountOptions;
  };

  config = lib.mkIf cfg.enable {
    local.dockerStorage = {
      runtime = mountDefaults cfg.runtime.mount;
      volumes = mountDefaults cfg.volumes.mount;
    };
    virtualisation.docker = {
      storageDriver = lib.mkDefault "overlay2";
      daemon.settings = {
        features.containerd-snapshotter = lib.mkDefault false;
        data-root = lib.mkDefault cfg.dataRoot;
      };
    };
    assertions = [
      {
        assertion = docker.enable;
        message = "Docker storage split requires rootful Docker.";
      }
      {
        assertion =
          lib.elem docker.storageDriver [
            null
            "overlay2"
          ]
          && (docker.daemon.settings.storage-driver or null) == "overlay2"
          && (docker.daemon.settings.features.containerd-snapshotter or false) != true;
        message = "Docker storage split requires storage-driver=overlay2 in daemon settings, not the containerd image store.";
      }
      {
        assertion =
          builtins.match ".*[[:space:]\"'](--storage-driver([=[:space:]\"'].*)?|-s.*)" " ${docker.extraOptions} "
          == null;
        message = "Docker storage split sets the driver in daemon settings. Remove --storage-driver/-s from virtualisation.docker.extraOptions and use virtualisation.docker.storageDriver instead.";
      }
      {
        assertion =
          docker.daemon.settings.data-root == cfg.dataRoot
          &&
            builtins.match ".*[[:space:]\"'](--data-root([=[:space:]\"'].*)?|-g.*)" " ${docker.extraOptions} "
            == null;
        message = "Docker storage split requires matching data-root settings and no --data-root/-g CLI override.";
      }
      {
        assertion =
          lib.elem (docker.daemon.settings.userns-remap or "") [ null "" ]
          && builtins.match ".*[[:space:]\"']--userns-remap([=[:space:]\"'].*)?" " ${docker.extraOptions} " == null;
        message = "Docker storage split does not support daemon-wide userns-remap, which relocates the volumes directory.";
      }
      {
        assertion = runtimeSource == null || runtimeSource != volumesSource;
        message = "Docker storage split requires different runtime and volume sources.";
      }
    ];
    fileSystems = lib.mapAttrs (
      _: mount:
      mount
      // {
        options = lib.unique (
          mount.options
          ++ [
            "nofail"
            "x-systemd.before=local-fs.target"
          ]
        );
      }
    ) mounts;

    systemd.sockets.docker = gated;
    systemd.services.docker = gated;
    systemd.services.docker-storage-guard = {
      description = "Verify Docker runtime and volume filesystems";
      unitConfig.DefaultDependencies = false;
      after = [
        "local-fs.target"
        "zfs-mount.service"
      ]
      ++ mountUnits;
      wants = mountUnits;
      before = [
        "docker.socket"
        "docker.service"
        "shutdown.target"
      ];
      conflicts = [ "shutdown.target" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = false;
        ExecStart = lib.getExe guard;
      };
    };
  };
}
