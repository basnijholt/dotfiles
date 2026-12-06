{ lib, ... }:

{
  networking.hostName = "sfu-us";
  networking.enableIPv6 = false;
  networking.interfaces.eth0 = {
    useDHCP = lib.mkForce false;
    ipv4.addresses = [
      {
        address = "192.168.1.9";
        prefixLength = 24;
      }
    ];
  };
  networking.defaultGateway = {
    address = "192.168.1.1";
    interface = "eth0";
  };
  networking.nameservers = lib.mkForce [
    "1.1.1.1"
    "8.8.8.8"
  ];
  services.resolved.settings.Resolve.Domains = lib.mkForce [ ];

  networking.nftables.enable = true;
  networking.firewall = {
    enable = true;
    allowedTCPPorts = [ 7881 ];
    allowedUDPPorts = [ 7882 ];
    extraInputRules = ''
      ip saddr 192.168.1.0/24 tcp dport 22 accept
      ip saddr 192.168.1.6 tcp dport 7880 accept
    '';
  };
  networking.nftables.tables.lan-isolation = {
    family = "inet";
    # Permit replies to incoming LAN connections, but not new connections to the LAN.
    content = ''
      chain output {
        type filter hook output priority filter; policy accept;
        meta nfproto ipv6 counter drop;
        oifname "lo" accept;
        ip daddr { 224.0.0.0/4, 255.255.255.255 } counter drop;
        ct state established,related accept;
        ip daddr { 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.168.0.0/16 } counter drop;
      }
    '';
  };
}
