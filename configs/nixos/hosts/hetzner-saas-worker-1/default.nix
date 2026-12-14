# Hetzner Cloud VPS (x86_64) - K3s worker for MindRoom SaaS.
{ lib, ... }:

let
  sshKeys = (import ../../common/ssh-keys.nix).sshKeys;
  k3sTokenFile = "/var/lib/mindroom-saas/k3s-token";
in
{
  imports = [
    ../../optional/zfs-sanoid.nix
    ../../optional/zfs-disk-alert.nix
    ./networking.nix
  ];

  # A release pre-pulls several GB of images, so warn earlier than the default.
  local.zfsDiskAlert = {
    warnGiB = 15;
    critGiB = 6;
  };

  system.stateVersion = "25.05";

  # Cloud overrides of the common stack (no LAN cache, no reverse DNS).
  nix.settings = {
    substituters = lib.mkForce [
      "https://cache.nixos.org/"
      "https://nix-community.cachix.org"
    ];
    trusted-public-keys = lib.mkForce [
      "cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY="
      "nix-community.cachix.org-1:mB9FSh9qf2dCimDSUo8Zy7bkq5CX+/rkCWyvRCYg3Fs="
    ];
    max-jobs = 1;
    cores = 2;
  };

  services.openssh.settings = {
    PermitRootLogin = lib.mkForce "prohibit-password";
    UseDns = lib.mkForce false;
  };

  users.users.root.openssh.authorizedKeys.keys = sshKeys;
  security.sudo.wheelNeedsPassword = false;

  services.sanoid.datasets."zroot/containerd" = {
    autosnap = false;
    autoprune = false;
  };

  systemd.tmpfiles.rules = [ "d /var/lib/mindroom-saas 0700 root root -" ];
  systemd.services.k3s.unitConfig = {
    RequiresMountsFor = [ "/var/lib/rancher/k3s/agent/containerd" ];
    ConditionPathExists = k3sTokenFile;
  };

  services.k3s = {
    enable = true;
    role = "agent";
    serverAddr = "https://10.10.0.2:6443";
    tokenFile = k3sTokenFile;
    extraFlags = [
      "--node-ip=10.10.0.3"
      "--node-external-ip=135.181.108.255"
      "--flannel-iface=eth1"
    ];
  };

  zramSwap = {
    enable = true;
    memoryPercent = 50;
  };
  # Use a drop-in so the generated zram unit is not shadowed on switch.
  systemd.units."systemd-zram-setup@zram0.service" = {
    overrideStrategy = "asDropin";
    text = ''
      [Service]
      X-RestartIfChanged=false
      X-StopIfChanged=false
    '';
  };
}
