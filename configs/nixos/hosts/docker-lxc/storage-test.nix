# From configs/nixos on Linux: nix build --no-link --impure -f hosts/docker-lxc/storage-test.nix
let
  pkgs = (builtins.getFlake (toString ../..)).inputs.nixpkgs.legacyPackages.x86_64-linux;
in
pkgs.testers.runNixOSTest {
  name = "docker-lxc-storage";
  requiredFeatures.kvm = false;
  nodes.machine = { lib, pkgs, ... }: {
    imports = [ ./storage.nix ];
    local.dockerStorageSplit = true;
    boot.supportedFilesystems = [ "zfs" ];
    networking.hostId = "8425e349";
    virtualisation.emptyDiskImages = [ 2048 ];
    virtualisation.docker.enableOnBoot = false;
    # Exercise the real pre-start guard without launching an engine.
    systemd.services.docker.serviceConfig = {
      ExecStart = lib.mkForce [ "" "${pkgs.coreutils}/bin/true" ];
      Type = lib.mkForce "oneshot";
      Restart = lib.mkForce "no";
    };
  };
  testScript = ''
    machine.wait_for_unit("multi-user.target")
    start = "systemctl start docker.service"

    def reject(reason: str) -> None:
        machine.fail(start)
        machine.succeed(f"journalctl -u docker.service -I | grep -F '{reason}'",
                        "systemctl reset-failed docker.service")

    reject("visible writable ZFS mount ssd/scratch/docker")
    machine.succeed("zpool create -O mountpoint=none ssd /dev/vdb",
                    "zfs create -p -o mountpoint=legacy ssd/scratch/docker",
                    "zfs create -p -o mountpoint=legacy ssd/docker/volumes",
                    "mkdir -p /var/lib/docker",
                    "mount -t zfs ssd/scratch/docker /var/lib/docker",
                    "mkdir -p /var/lib/docker/volumes",
                    "echo stale >/var/lib/docker/volumes/metadata.db")
    reject("visible writable ZFS mount ssd/docker/volumes")
    machine.succeed("mount -t zfs ssd/docker/volumes /var/lib/docker/volumes")
    reject("Missing Docker volume metadata")
    machine.succeed("echo migrated >/var/lib/docker/volumes/metadata.db", start)
    machine.succeed("mount -o remount,ro /var/lib/docker/volumes")
    reject("visible writable ZFS mount ssd/docker/volumes")
    # A non-recursive bind hides the volumes disk and exposes the stale metadata.
    machine.succeed("mount -o remount,rw /var/lib/docker/volumes", start,
                    "mount --bind /var/lib/docker /var/lib/docker")
    reject("Docker needs visible writable ZFS mount")
  '';
}
