# Hetzner Cloud networking configuration for the MindRoom SaaS K3s worker.
{ lib, ... }:

{
  networking.hostName = "hetzner-saas-worker-1";
  # Share the hostId with the bootstrap config for ZFS pool import.
  networking.hostId = "5aa5c001";

  systemd.network.enable = true;
  systemd.network.wait-online.enable = false;
  networking.useDHCP = lib.mkDefault false;

  systemd.network.networks."30-wan" = {
    matchConfig.Name = "eth0";
    address = [ "135.181.108.255/32" ];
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
    address = [ "10.10.0.3/32" ];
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
    allowedTCPPorts = [ 22 ];
    interfaces.eth1 = {
      allowedTCPPorts = [ 10250 ];
      allowedUDPPorts = [ 8472 ];
    };
    checkReversePath = "loose";
  };
}
