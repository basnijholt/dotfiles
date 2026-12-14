# Hetzner Cloud networking configuration for the MindRoom SaaS K3s control plane.
{ lib, ... }:

{
  networking.hostName = "hetzner-saas";
  # Here rather than in default.nix so the bootstrap config, which imports
  # this file, installs with the same hostId the pool is later imported with.
  networking.hostId = "5aa5c0de";

  systemd.network.enable = true;
  systemd.network.wait-online.enable = false;
  networking.useDHCP = lib.mkDefault false;

  systemd.network.networks."30-wan" = {
    matchConfig.Name = "eth0";
    address = [ "46.62.174.103/32" ];
    networkConfig = {
      DNS = [
        "1.1.1.1"
        "8.8.8.8"
      ];
    };
    routes = [
      {
        Gateway = "172.31.1.1";
        GatewayOnLink = true;
      }
    ];
  };

  systemd.network.networks."40-private" = {
    matchConfig.Name = "eth1";
    address = [ "10.10.0.2/32" ];
    linkConfig.MTUBytes = "1450";
    routes = [
      {
        Destination = "10.10.0.0/16";
        Gateway = "10.10.0.1";
        GatewayOnLink = true;
      }
    ];
  };

  networking.nameservers = lib.mkForce [
    "1.1.1.1"
    "8.8.8.8"
    "100.100.100.100"
  ];

  networking.firewall = {
    enable = true;
    trustedInterfaces = [
      "cni0"
      "flannel.1"
    ];
    allowedTCPPorts = [
      22
      80
      443
    ];
    interfaces.tailscale0.allowedTCPPorts = [ 6443 ];
    interfaces.eth1 = {
      allowedTCPPorts = [
        6443
        10250
      ];
      allowedUDPPorts = [ 8472 ];
    };
    checkReversePath = "loose";
  };
}
