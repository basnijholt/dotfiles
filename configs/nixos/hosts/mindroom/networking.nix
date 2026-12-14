{ ... }:

{
  networking.hostName = "mindroom";
  networking.nftables.enable = true;
  networking.firewall.enable = true;
  networking.firewall.allowedTCPPorts = [
    80   # Caddy HTTP
    443  # Caddy HTTPS
  ];
  networking.firewall.interfaces.tailscale0.allowedTCPPorts = [
    8766  # MindRoom frontend/API via Tailscale IP / MagicDNS
  ];
  # Workers on mindroom-worker-net-1e8cf4cc188b use the deterministic
  # mr-61dd7d5930ee bridge for the capability-only gateway (8767) and egress
  # broker (8768), not the general API (8766).
  networking.firewall.interfaces."mr-61dd7d5930ee".allowedTCPPorts = [
    8767  # mindroom-chat isolated script gateway + Agent CLI
    8768  # mindroom-chat egress broker
  ];
}
