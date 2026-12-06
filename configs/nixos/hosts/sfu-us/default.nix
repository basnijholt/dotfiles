# Vultr Seattle VPS (x86_64) - US-West LiveKit SFU for MindRoom.
{ config, lib, ... }:

let
  sshKeys = (import ../../common/ssh-keys.nix).sshKeys;
  sfuUsDomain = (import ../hetzner-matrix/constants.nix).sfuUsDomain;
in
{
  imports = [
    ./networking.nix
    ./secrets-config.nix
  ];

  services.fwupd.enable = lib.mkForce false;
  services.syncthing.enable = lib.mkForce false;
  services.tailscale.enable = lib.mkForce true;
  # Do not open the common stack's public Mosh port range on this VPS.
  programs.mosh.enable = lib.mkForce false;

  services.openssh.settings = {
    PermitRootLogin = lib.mkForce "prohibit-password";
    UseDns = lib.mkForce false;
    AllowAgentForwarding = lib.mkForce false;
    X11Forwarding = lib.mkForce false;
  };
  users.users.root.openssh.authorizedKeys.keys = sshKeys;
  security.sudo.wheelNeedsPassword = false;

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
    cores = 1;
  };

  zramSwap = {
    enable = true;
    memoryPercent = 50;
  };
  # Keep the generated zram instance untouched during switch-to-configuration.
  # This must be a drop-in: a concrete systemd-zram-setup@zram0.service would
  # shadow zram-generator's unit and boot without zram swap.
  # Do not use systemd.services."systemd-zram-setup@zram0" here: that creates
  # the concrete unit and can reproduce the no-ExecStart/OOM failure mode.
  systemd.units."systemd-zram-setup@zram0.service" = {
    overrideStrategy = "asDropin";
    text = ''
      [Service]
      X-RestartIfChanged=false
      X-StopIfChanged=false
    '';
  };

  services.livekit = {
    enable = true;
    keyFile = config.age.secrets.livekit-keys-us.path;
    settings = {
      port = 7880;
      rtc = {
        use_external_ip = true;
        tcp_port = 7881;
        udp_port = 7882;
        # LiveKit prefers a port range over the UDP mux when both are set.
        port_range_start = 0;
        port_range_end = 0;
      };
      room.auto_create = false;
    };
  };
  systemd.services.livekit.restartTriggers = [ config.age.secrets.livekit-keys-us.file ];

  services.caddy = {
    enable = true;
    virtualHosts."${sfuUsDomain}".extraConfig = ''
      # Only expose WebRTC client signaling publicly; LiveKit Twirp RoomService
      # stays private over Tailscale on port 7880.
      @rtc path /rtc /rtc/*
      handle @rtc {
        reverse_proxy 127.0.0.1:7880
      }
      handle {
        respond 404
      }
    '';
  };
}
