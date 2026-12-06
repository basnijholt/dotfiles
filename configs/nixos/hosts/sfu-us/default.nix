{
  config,
  lib,
  pkgs,
  utils,
  ...
}:

let
  cfg = config.services.livekit;
  format = pkgs.formats.json { };
  settings = lib.filterAttrsRecursive (_: v: v != null) cfg.settings;
in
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
        # LiveKit prefers a port range over the UDP mux when both are set.
        port_range_start = 0;
        port_range_end = 0;
      };
      room.auto_create = false;
    };
  };

  users.users.livekit = {
    isSystemUser = true;
    group = "livekit";
  };
  users.groups.livekit = { };

  systemd.services.livekit = {
    restartTriggers = [ config.age.secrets.livekit-keys-us.file ];
    # Incus resets LoadCredential via a global drop-in in unprivileged LXC.
    # Keep nixpkgs' JSON config and run as the owner of the agenix key instead.
    serviceConfig = {
      DynamicUser = lib.mkForce false;
      User = "livekit";
      Group = "livekit";
      LoadCredential = lib.mkForce [ ];
      ExecStart = lib.mkForce (
        utils.escapeSystemdExecArgs [
          (lib.getExe cfg.package)
          "--config=${format.generate "livekit.json" settings}"
          "--key-file=${cfg.keyFile}"
        ]
      );
    };
  };

  systemd.timers.livekit-wan-ip-watch = {
    wantedBy = [ "timers.target" ];
    timerConfig.OnCalendar = "*:0/5";
  };

  systemd.services.livekit-wan-ip-watch = {
    description = "Refresh LiveKit's advertised IP after a WAN address change";
    path = [ pkgs.curl ];
    serviceConfig.Type = "oneshot";
    script = ''
      pattern='^([0-9]{1,3}\.){3}[0-9]{1,3}$'
      for url in https://api.ipify.org https://checkip.amazonaws.com; do
        ip=$(curl -4fsS --max-time 5 "$url") && [[ $ip =~ $pattern ]] || continue
        state=/run/livekit-wan-ip
        previous=$(cat "$state" 2>/dev/null) || previous=
        [[ $ip != "$previous" ]] || exit 0
        printf '%s\n' "$ip" > "$state" || exit 1
        [[ -z $previous ]] || exec ${pkgs.systemd}/bin/systemctl try-restart livekit.service
        exit 0
      done
      echo "No valid WAN IPv4 from either endpoint" >&2
    '';
  };

  services.tailscale.enable = lib.mkForce false;
  services.syncthing.enable = lib.mkForce false;
  services.fwupd.enable = lib.mkForce false;
  programs.mosh.enable = lib.mkForce false;
  services.openssh.openFirewall = lib.mkForce false;
  services.earlyoom.enable = lib.mkForce false;

  # Unprivileged non-nested Incus LXC cannot mount /proc in the Nix sandbox for Comin builds.
  nix.settings.sandbox = lib.mkForce false;
  nix.settings.substituters = lib.mkForce [ "https://cache.nixos.org/" ];
}
