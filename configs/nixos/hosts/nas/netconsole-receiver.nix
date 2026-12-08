# Receive pc's kernel messages (../pc/netconsole.nix) into the journal, so a
# pc crash that never reaches pc's own disk still leaves a trace here:
#   journalctl -u netconsole-pc
# UDP 6666 arrives on br0, which networking.nix already trusts.
{ pkgs, ... }:

{
  systemd.services.netconsole-pc = {
    description = "Receive pc kernel messages (netconsole, UDP 6666)";
    wantedBy = [ "multi-user.target" ];
    after = [ "network.target" ];
    serviceConfig = {
      ExecStart = "${pkgs.socat}/bin/socat -u UDP-RECV:6666 STDOUT";
      DynamicUser = true;
      Restart = "always";
      RestartSec = 5;
    };
  };
}
