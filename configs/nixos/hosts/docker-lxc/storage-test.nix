# From configs/nixos on Linux: nix build --no-link --impure -f hosts/docker-lxc/storage-test.nix
let
  pkgs = (builtins.getFlake (toString ../..)).inputs.nixpkgs.legacyPackages.x86_64-linux;
in
pkgs.testers.runNixOSTest {
  name = "docker-lxc-storage";
  requiredFeatures.kvm = false;
  nodes.machine = { lib, pkgs, ... }: {
    imports = [ ./storage.nix ./rclone-b2-backup.nix ];
    local.dockerStorageSplit = true;
    boot.supportedFilesystems = [ "zfs" ];
    networking.hostId = "8425e349";
    virtualisation.emptyDiskImages = [ 2048 2048 ];
    systemd.services.rclone-b2-backup = {
      unitConfig.ConditionPathExists = lib.mkForce "/";
      path = lib.mkBefore [ (pkgs.writeShellScriptBin "rclone" ''echo "$*" >> /run/syncs'') ];
    };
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

    def reject(reason: str, unit: str = "docker") -> None:
        machine.fail(f"systemctl start {unit}.service")
        machine.succeed(f"journalctl -u {unit}.service -I | grep -F '{reason}'",
                        f"systemctl reset-failed {unit}.service")

    reject("Missing ZFS mount ssd/scratch/docker")
    machine.succeed("zpool create -O mountpoint=none ssd /dev/vdb",
                    "zfs create -p -o mountpoint=legacy ssd/scratch/docker",
                    "zfs create -p -o mountpoint=legacy ssd/docker/volumes",
                    "mkdir -p /var/lib/docker",
                    "mount -t zfs ssd/scratch/docker /var/lib/docker",
                    "mkdir -p /var/lib/docker/volumes",
                    "echo stale >/var/lib/docker/volumes/metadata.db")
    reject("Missing ZFS mount ssd/docker/volumes")
    machine.succeed("mount -t zfs ssd/docker/volumes /var/lib/docker/volumes")
    reject("Missing Docker volume metadata")
    machine.succeed("echo migrated >/var/lib/docker/volumes/metadata.db", start)
    machine.succeed("mount -o remount,ro /var/lib/docker/volumes")
    reject("Expected writable ZFS mount ssd/docker/volumes")
    # A non-recursive bind hides the volumes disk and exposes the stale metadata.
    machine.succeed("mount -o remount,rw /var/lib/docker/volumes", start,
                    "mount --bind /var/lib/docker /var/lib/docker")
    reject("Hidden ZFS mount")

    backup = "rclone-b2-backup"
    mirror = "/mnt/tank/backups/ssd/docker/volumes"
    machine.succeed("zpool create -O mountpoint=none tank /dev/vdc",
                    "zfs create -p -o mountpoint=legacy tank/backups/ssd/docker/volumes",
                    f"mkdir -p {mirror}", f"mount -t zfs tank/backups/ssd/docker/volumes {mirror}")
    reject("read-only ZFS mount", backup)
    machine.succeed(f"mount -o remount,ro {mirror}")
    reject("Missing Docker volume metadata", backup)
    machine.fail("grep -F b2-encrypted:/volumes /run/syncs")
    machine.succeed("test ! -e /var/lib/rclone-b2-backup/last-success-epoch",
                    f"mount -o remount,rw {mirror}", f"echo mirrored >{mirror}/metadata.db",
                    f"mount -o remount,ro {mirror}", f"systemctl start {backup}",
                    f"grep -F 'sync {mirror} b2-encrypted:/volumes --links --exclude /backingFsBlockDev' /run/syncs")
  '';
}
