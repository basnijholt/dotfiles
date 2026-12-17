{ lib, ... }:

{
  imports = [
    # Optional modules (Tier 2)
    ../../optional/power.nix
    ../../optional/ups-client.nix
    ../../optional/zfs-sanoid.nix

    # Host-specific modules (Tier 3)
    ./b2-backup.nix
    ./friend-backups.nix
    ./health.nix
    ./identity.nix
    ./networking.nix
    ./storage.nix
    ./nfs.nix
    ./replication.nix
    ./samba.nix
    ./virtualization.nix
    ./zfs-unlock.nix
  ];

  options.local.nasDockerStorageSplit = {
    enable = lib.mkEnableOption "NAS backup policy and offline Incus devices for split Docker storage";
    guestIntegration = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        When the NAS storage split is enabled, reconcile the offline Incus devices and
        enforce split-volume B2 checks. Disable during staging or rollback to keep
        the ZFS backup policy without managing the guest's split storage.
      '';
    };
  };

  config = {
    # The live workload runs Syncthing in Docker, not as a host-level service.
    services.syncthing.enable = lib.mkForce false;

    security.polkit.extraConfig = ''
      polkit.addRule(function(action, subject) {
        if (
          subject.user == "fwupd-refresh" &&
          (
            action.id == "org.freedesktop.fwupd.get-remotes" ||
            action.id == "org.freedesktop.fwupd.refresh-remote"
          )
        ) {
          return polkit.Result.YES;
        }
      });
    '';

    networking.hostId = "4ce3f761";
  };
}
