{ lib, ... }:

{
  networking = {
    hostName = "sfu-us";
    useDHCP = lib.mkDefault false;
    nameservers = lib.mkForce [
      "1.1.1.1"
      "8.8.8.8"
      "100.100.100.100"
    ];

    firewall = {
      enable = true;
      allowedTCPPorts = [
        22
        80
        443
        7881
      ];
      allowedUDPPorts = [ 7882 ];
      # LiveKit's Twirp RoomService API stays private over Tailscale.
      interfaces.tailscale0.allowedTCPPorts = [ 7880 ];
      checkReversePath = "loose";
    };
  };

  systemd.network = {
    enable = true;
    wait-online.enable = false;
    networks."30-wan" = {
      matchConfig.Name = "en* eth*";
      networkConfig = {
        DHCP = "ipv4";
        DNS = [
          "1.1.1.1"
          "8.8.8.8"
        ];
      };
    };
  };
}
