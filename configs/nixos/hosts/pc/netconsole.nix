# Stream kernel messages to the nas over UDP, so a crash that never reaches
# the local journal still leaves a trace. Read them with:
#   ssh nas journalctl -u netconsole-pc
# Receiver: ../nas/netconsole-receiver.nix
{ pkgs, ... }:

{
  systemd.services.netconsole = {
    description = "Send kernel messages to the nas (netconsole)";
    wantedBy = [ "multi-user.target" ];
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      # <src-port>@<src-ip>/<dev>,<tgt-port>@<tgt-ip>/<tgt-mac>; an empty MAC
      # broadcasts on the LAN, so the nas's MAC does not need to be pinned here.
      ExecStart = "${pkgs.kmod}/bin/modprobe netconsole netconsole=@/br0,6666@192.168.1.4/";
      ExecStop = "${pkgs.kmod}/bin/modprobe -r netconsole";
    };
  };
}
