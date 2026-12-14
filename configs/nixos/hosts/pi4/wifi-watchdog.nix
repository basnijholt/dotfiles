# NetworkManager blocks autoconnect after asking for new secrets when no secret
# agent answers. A manual nmcli connection up bypasses the block.
{ lib, pkgs, ... }:

let
  watchdog = pkgs.writeShellApplication {
    name = "pi4-wifi-watchdog";
    runtimeInputs = with pkgs; [
      coreutils
      iputils
      networkmanager
      systemd
    ];
    text = ''
      dry=
      [[ ''${DRY_RUN:-} == 1 ]] && dry=-dry-run
      failing_since="/run/pi4-wifi-watchdog$dry/failing-since"
      reboots="/var/lib/pi4-wifi-watchdog$dry/reboots"
      log() { echo "<$1>$2"; }
      act() {
        log 4 "$*"
        [ -n "$dry" ] || "$@" || log 3 "failed: $*"
      }
      if ping -q -c 3 -W 3 "''${GATEWAY:-192.168.1.1}" >/dev/null ||
        ping -q -c 3 -W 3 "''${NAS:-192.168.1.4}" >/dev/null; then
        [[ -e $failing_since || -e $reboots ]] && log 5 "LAN reachable again"
        rm -f "$failing_since" "$reboots"
        exit 0
      fi
      mkdir -p "''${failing_since%/*}" "''${reboots%/*}"
      # Uptime and /run resetting at boot prevent a reboot within 30 min of boot.
      now="''${UPTIME:-$(cut -d. -f1 /proc/uptime)}"
      [[ -e $failing_since ]] || echo "$now" >"$failing_since"
      down=$(((now - $(<"$failing_since")) / 60))
      log 4 "gateway and NAS unreachable, outage at $down min"
      act nmcli --wait 60 connection up Home-WiFi
      (( down >= 30 )) || exit 0

      today="''${TODAY:-$(date +%F)}"
      read -r day count 2>/dev/null <"$reboots" || count=0
      [[ ''${day:-} == "$today" && $count =~ ^(0|[1-9][0-9]*)$ ]] || count=0
      if [ "$count" -lt 3 ]; then
        printf '%s %d\n' "$today" "$((count + 1))" >"$reboots"
        act systemctl reboot
      else
        log 4 "daily reboot cap reached (3); will keep reconnecting"
      fi
    '';
  };
in
{
  environment.systemPackages = [ watchdog ];
  systemd.services.pi4-wifi-watchdog = {
    description = "Reconnect Wi-Fi when the LAN stops answering";
    after = [ "NetworkManager.service" ];
    serviceConfig.Type = "oneshot";
    serviceConfig.ExecStart = lib.getExe watchdog;
    serviceConfig.TimeoutStartSec = "5min";
  };
  systemd.timers.pi4-wifi-watchdog = {
    wantedBy = [ "timers.target" ];
    timerConfig.OnBootSec = "5min";
    timerConfig.OnUnitInactiveSec = "2min";
  };
}
