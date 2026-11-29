# Wi-Fi watchdog: the pi4 has no Ethernet, and NetworkManager stops
# autoconnecting for good once an activation fails with "asking for new
# secrets" on a headless host (no secret agent answers, so the profile is
# blocked until NM restarts). That kept the pi4, and with it the NAS's
# Tang/ZFS unlock, offline for days. Ping the gateway and escalate:
# reconnect, then toggle the radio, then reload brcmfmac, then reboot.
{ lib, pkgs, ... }:

let
  watchdog = pkgs.writeShellApplication {
    name = "pi4-wifi-watchdog";
    runtimeInputs = with pkgs; [
      coreutils
      iputils
      kmod
      networkmanager
      systemd
    ];
    text = ''
      # Overridable for testing: GATEWAY=192.0.2.1 DRY_RUN=1 pi4-wifi-watchdog
      gateway="''${GATEWAY:-192.168.1.1}"
      connection="Home-WiFi"
      run=/run/pi4-wifi-watchdog        # cleared on boot: the current outage
      state=/var/lib/pi4-wifi-watchdog  # survives reboots: reboot backoff
      mkdir -p "$run" "$state"

      # journald reads the <N> prefix as the syslog priority.
      log() { echo "<$1>$2"; }
      act() {
        log 4 "$*"
        if [ -n "''${DRY_RUN:-}" ]; then return 0; fi
        "$@" || log 3 "failed: $*"
      }

      if ping -q -c 3 -W 3 "$gateway" >/dev/null; then
        if [ -e "$run/failing-since" ]; then
          log 5 "gateway $gateway reachable again"
        fi
        rm -f "$run"/* "$state/reboots"
        exit 0
      fi

      # Uptime, not wall clock: the Pi has no RTC and no NTP while offline.
      now="$(cut -d. -f1 /proc/uptime)"
      if [ ! -e "$run/failing-since" ]; then
        echo "$now" >"$run/failing-since"
      fi
      down=$(((now - $(cat "$run/failing-since")) / 60))
      log 4 "gateway $gateway unreachable, outage at $down min"

      # First reboot after 30 min of outage; each reboot that did not bring
      # the gateway back doubles the wait, up to one reboot a day. The
      # outage clock restarts at boot, so a reboot can never follow boot
      # within 30 min.
      reboots="$(cat "$state/reboots" 2>/dev/null || echo 0)"
      reboot_after=1440
      if [ "$reboots" -lt 6 ]; then
        reboot_after=$((30 << reboots))
      fi

      if [ "$down" -ge "$reboot_after" ]; then
        log 2 "rebooting: watchdog reboot $((reboots + 1)) since the gateway last answered"
        if [ -z "''${DRY_RUN:-}" ]; then
          echo $((reboots + 1)) >"$state/reboots"
        fi
        act systemctl reboot
        exit 0
      fi

      if [ "$down" -ge 12 ] && [ ! -e "$run/reloaded-module" ]; then
        touch "$run/reloaded-module"
        # brcmfmac_wcc (newer kernels) holds a reference to brcmfmac.
        if [ -d /sys/module/brcmfmac_wcc ]; then
          act modprobe -r brcmfmac_wcc
        fi
        if [ -d /sys/module/brcmfmac ]; then
          act modprobe -r brcmfmac
        fi
        act sleep 5
        act modprobe brcmfmac
        act sleep 20
      elif [ "$down" -ge 6 ] && [ ! -e "$run/toggled-radio" ]; then
        touch "$run/toggled-radio"
        act nmcli radio wifi off
        act sleep 5
        act nmcli radio wifi on
        act sleep 10
      fi

      # A manual activation ignores NM's autoconnect blocks and reads the
      # PSK from the system profile.
      act nmcli --wait 60 connection up "$connection"
    '';
  };
in
{
  environment.systemPackages = [ watchdog ];

  systemd.services.pi4-wifi-watchdog = {
    description = "Reconnect Wi-Fi when the gateway stops answering";
    after = [ "NetworkManager.service" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = lib.getExe watchdog;
      TimeoutStartSec = "5min";
    };
  };

  systemd.timers.pi4-wifi-watchdog = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "5min";
      OnUnitInactiveSec = "2min";
    };
  };
}
