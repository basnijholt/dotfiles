{ lib, ... }:

{
  networking = {
    hostName = "nas";
    domain = "local";
    useDHCP = false;
    networkmanager.enable = false;
    nftables.enable = true;
    nftables.tables.sfu-us-isolation = {
      # Native bridge hooks work with bridge-nf-call-iptables=0. Prerouting
      # covers both host input and LAN forwarding, without bridge conntrack
      # overhead for docker or dev-lxc.
      family = "bridge";
      content = ''
        set lan_udp_peers {
          type ipv4_addr . inet_service
          size 4096
          flags dynamic, timeout
          timeout 60s
        }

        chain prerouting {
          type filter hook prerouting priority -300; policy accept;
          iifname != "veth-sfu-us" accept
          ether type arp arp saddr ip 192.168.1.9 accept
          ether type arp drop
          ether type ip6 drop
          ether type != ip drop
          ip saddr != 192.168.1.9 drop

          # Allow replies from LiveKit HTTP, SSH, and ICE-TCP, not initial SYNs.
          ip daddr 192.168.1.6 tcp sport 7880 tcp flags & (syn | ack) != syn accept
          ip daddr 192.168.1.0/24 tcp sport { 22, 7881 } tcp flags & (syn | ack) != syn accept
          ip daddr . udp dport @lan_udp_peers udp sport 7882 accept
          ip daddr { 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.168.0.0/16, 224.0.0.0/4, 255.255.255.255 } drop
        }

        chain postrouting {
          type filter hook postrouting priority 300; policy accept;
          # Track only LAN peers that send ICE-UDP traffic to this SFU.
          oifname "veth-sfu-us" ip saddr 192.168.1.0/24 ip daddr 192.168.1.9 udp dport 7882 update @lan_udp_peers { ip saddr . udp sport timeout 60s }
        }
      '';
    };

    nameservers = lib.mkForce [
      "192.168.1.66"
      "8.8.8.8"
      "192.168.1.240"
    ];

    firewall = {
      enable = true;
      trustedInterfaces = [
        "br0"
        "incusbr0"
        "docker0"
      ];
    };
  };

  # Match the Docker/Incus bridge behavior used on pc. Docker may load
  # br_netfilter, but bridged Incus traffic should not traverse IP-family firewall chains.
  boot.kernel.sysctl = {
    "net.ipv4.ip_forward" = 1;
    "net.bridge.bridge-nf-call-iptables" = 0;
    "net.bridge.bridge-nf-call-ip6tables" = 0;
  };

  systemd.network = {
    enable = true;

    netdevs."20-br0".netdevConfig = {
      Kind = "bridge";
      Name = "br0";
      MACAddress = "e6:a9:ef:92:a4:76";
    };

    networks."30-enp4s0" = {
      matchConfig.Name = "enp4s0";
      networkConfig.Bridge = "br0";
      linkConfig.RequiredForOnline = "no";
    };

    networks."30-enp3s0" = {
      matchConfig.Name = "enp3s0";
      linkConfig.RequiredForOnline = "no";
    };

    networks."40-br0" = {
      matchConfig.Name = "br0";
      address = [ "192.168.1.4/24" ];
      networkConfig = {
        Gateway = "192.168.1.1";
        DNS = [
          "192.168.1.66"
          "8.8.8.8"
          "192.168.1.240"
        ];
        IPv6AcceptRA = true;
      };
      linkConfig = {
        RequiredForOnline = "routable";
        RequiredFamilyForOnline = "ipv4";
      };
    };
  };
}
