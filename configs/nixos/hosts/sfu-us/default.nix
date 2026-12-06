{ config, lib, ... }:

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
      };
      room.auto_create = false;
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
