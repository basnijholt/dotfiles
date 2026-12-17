{ pkgs }:

let
  storage = {
    imports = [ ./docker-storage.nix ];
    services.dockerStorage = {
      enable = true;
      runtime = "storage/runtime";
      volumes = "storage/volumes";
    };
  };
in
pkgs.testers.runNixOSTest {
  name = "docker-storage";
  requiredFeatures.kvm = false;
  nodes.machine = { lib, pkgs, ... }: {
    imports = [ storage ];
    boot.supportedFilesystems = [ "zfs" ];
    networking.hostId = "8425e349";
    virtualisation.emptyDiskImages = [ 2048 ];
    # QEMU replaces fileSystems, so copy the two native mount definitions.
    virtualisation.fileSystems = lib.getAttrs [ "/var/lib/docker" "/var/lib/docker/volumes" ] (pkgs.nixos storage).config.fileSystems;
    virtualisation.docker.enableOnBoot = false;
    systemd.services.docker.serviceConfig = {
      ExecStart = lib.mkForce [ "" "${pkgs.coreutils}/bin/true" ];
      Type = lib.mkForce "oneshot";
      Restart = lib.mkForce "no";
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
                    "systemctl reset-failed docker.service", "systemctl start docker.service")
    machine.succeed("mkdir -p /tmp/masked/volumes", "echo masked >/tmp/masked/volumes/metadata.db",
                    "mount --bind /tmp/masked /var/lib/docker")
    machine.fail("systemctl start docker.service")
    machine.succeed("journalctl -u docker.service | grep -F 'Docker needs visible writable ZFS mount storage/runtime'")
  '';
}
