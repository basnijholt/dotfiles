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

    # Keep the firewall's input policy independent of Tailscale's accept rules.
    nftables.enable = true;
    firewall = {
      enable = true;
      allowedTCPPorts = [
        22
        80
        443
        7881
      ];
      allowedUDPPorts = [ 7882 ];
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
