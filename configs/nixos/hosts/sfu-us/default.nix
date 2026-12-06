# Vultr Seattle VPS (x86_64) - US-West LiveKit SFU for MindRoom.
{ config, lib, ... }:

let
  sshKeys = (import ../../common/ssh-keys.nix).sshKeys;
  inherit (import ../hetzner-matrix/constants.nix) sfuUsDomain hetznerMatrixIp;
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
    virtualHosts."${sfuUsDomain}" = {
      # LiveKit clients pass participant JWTs in the WebSocket URL.
      logFormat = ''
        output file ${config.services.caddy.logDir}/access-${sfuUsDomain}.log
        format filter {
          fields {
            request>uri query {
              delete access_token
            }
          }
        }
      '';
      extraConfig = ''
        # RTC signaling is public. Only hetzner-matrix can reach /twirp/* via Caddy's remote_ip matcher.
        # The firewall limits direct access to LiveKit port 7880 to loopback.
        @rtc path /rtc /rtc/*
        @twirp {
          path /twirp/*
          remote_ip ${hetznerMatrixIp}
        }
        handle @rtc {
          reverse_proxy 127.0.0.1:7880
        }
        handle @twirp {
          reverse_proxy 127.0.0.1:7880
        }
        handle {
          respond 404
        }
      '';
    };
  };
}
