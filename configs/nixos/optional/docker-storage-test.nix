{ pkgs }:

pkgs.testers.runNixOSTest {
  name = "docker-storage";
  requiredFeatures.kvm = false;
  nodes.machine = { lib, pkgs, ... }: {
    imports = [ ./docker-storage.nix ];
    boot.supportedFilesystems = [ "zfs" ];
    networking.hostId = "8425e349";
    virtualisation.emptyDiskImages = [ 2048 ];
    virtualisation.docker.enableOnBoot = false;
    services.dockerStorage = {
      enable = true;
      runtime = "storage/runtime";
      volumes = "storage/volumes";
    };
    # Exercise the real mount dependencies and preStart without running an engine.
    systemd.services.docker.serviceConfig = {
      ExecStart = lib.mkForce [ "" "${pkgs.coreutils}/bin/true" ];
      Type = lib.mkForce "oneshot";
      RemainAfterExit = true;
    };
  };
  testScript = ''
    machine.wait_for_unit("multi-user.target")
    machine.fail("systemctl start docker.service")
    machine.succeed("zpool create -O mountpoint=none storage /dev/vdb")
    for dataset in ["runtime", "volumes"]:
        machine.succeed(f"zfs create -o mountpoint=legacy storage/{dataset}")
    machine.succeed("systemctl reset-failed",
                    "systemctl start var-lib-docker.mount var-lib-docker-volumes.mount")
    machine.fail("systemctl start docker.service")
    machine.succeed("journalctl -u docker.service | grep -F 'Missing Docker volume metadata'",
                    "echo migrated >/var/lib/docker/volumes/metadata.db",
                    "systemctl reset-failed docker.service", "systemctl start docker.service",
                    "systemctl is-active docker.service", "systemctl stop docker.service")
    machine.succeed("mkdir -p /tmp/masked/volumes", "echo masked >/tmp/masked/volumes/metadata.db",
                    "mount --bind /tmp/masked /var/lib/docker")
    machine.fail("systemctl start docker.service")
    machine.succeed("journalctl -u docker.service | grep -F 'Docker needs visible writable ZFS mount storage/runtime'")
  '';
}
