# Hetzner Cloud x86_64 disk configuration with ZFS (CPX, UEFI boot).
{ lib, ... }:
let
  common = (import ../../common/disko-zfs.nix) {
    device = "/dev/sda";
    espLabel = "ESP-SAASW1";
  };
in
{
  disko.devices = lib.recursiveUpdate common.disko.devices {
    # Keep replaceable container images out of snapshots of zroot/var.
    zpool.zroot.datasets.containerd = {
      type = "zfs_fs";
      mountpoint = "/var/lib/rancher/k3s/agent/containerd";
      options = {
        mountpoint = "legacy";
        "com.sun:auto-snapshot" = "false";
      };
    };
  };
}
