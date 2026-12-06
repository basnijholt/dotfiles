{
  config,
  lib,
  pkgs,
  utils,
  ...
}:

let
  cfg = config.services.livekit;
  format = pkgs.formats.json { };
  settings = lib.filterAttrsRecursive (_: v: v != null) cfg.settings;
in
{
  imports = [
    ./networking.nix
    ./secrets-config.nix
  ];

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

  users.users.livekit = {
    isSystemUser = true;
    group = "livekit";
  };
  users.groups.livekit = { };

  systemd.services.livekit = {
    restartTriggers = [ config.age.secrets.livekit-keys-us.file ];
    # Incus resets LoadCredential via a global drop-in in unprivileged LXC.
    # Keep nixpkgs' JSON config and run as the owner of the agenix key instead.
    serviceConfig = {
      DynamicUser = lib.mkForce false;
      User = "livekit";
      Group = "livekit";
      LoadCredential = lib.mkForce [ ];
      ExecStart = lib.mkForce (
        utils.escapeSystemdExecArgs [
          (lib.getExe cfg.package)
          "--config=${format.generate "livekit.json" settings}"
          "--key-file=${cfg.keyFile}"
        ]
      );
    };
  };

  services.tailscale.enable = lib.mkForce false;
  services.syncthing.enable = lib.mkForce false;
  services.fwupd.enable = lib.mkForce false;
  programs.mosh.enable = lib.mkForce false;
  services.openssh.openFirewall = lib.mkForce false;
  services.earlyoom.enable = lib.mkForce false;
  nix.settings.substituters = lib.mkForce [ "https://cache.nixos.org/" ];
}
