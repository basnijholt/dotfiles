{
  config,
  lib,
  pkgs,
  ...
}:

let
  split = config.local.nasDockerStorageSplit;
  ntfyUrl = "http://192.168.1.6:8089/nas-alerts";
  ntfyPriority = "high";
  heartbeatUrlFile = "/etc/nas-heartbeat-url";
  # An hourly check that keeps failing for the same reason alerts again only
  # this often. A different failure alerts right away.
  repeatAlertSeconds = 12 * 3600;

  nasHealthAlert = pkgs.writeShellScriptBin "nas-health-alert" ''
        set -euo pipefail

        subject="NAS health alert"
        args=()

        while [ "$#" -gt 0 ]; do
          case "$1" in
            -s)
              subject="''${2:-$subject}"
              shift 2
              ;;
            *)
              args+=("$1")
              shift
              ;;
          esac
        done

        body=""
        if [ -n "''${SMARTD_MESSAGE:-}" ]; then
          subject="''${SMARTD_SUBJECT:-SMARTD alert on nas}"
          body="$SMARTD_MESSAGE"
        fi

        stdin=""
        if ! [ -t 0 ]; then
          stdin="$(${pkgs.coreutils}/bin/cat || true)"
        fi
        if [ -n "$stdin" ]; then
          body="''${body:+$body

    }$stdin"
        fi
        if [ "''${#args[@]}" -gt 0 ]; then
          body="''${body:+$body

    }alert arguments: ''${args[*]}"
        fi
        if [ -z "$body" ]; then
          body="NAS health alert hook invoked without a message body."
        fi

        summary="$(printf '%s' "$body" | ${pkgs.coreutils}/bin/tr '\n' ' ' | ${pkgs.coreutils}/bin/cut -c1-500)"
        ${pkgs.util-linux}/bin/logger -t nas-health-alert -- "$subject: $summary"
        printf '%s\n\n%s\n' "$subject" "$body" | ${pkgs.util-linux}/bin/wall || true

        # ntfy rejects messages over ~4 KB with HTTP 400, and alert bodies
        # embed full systemctl status output, so send a truncated body —
        # the full text is always in the journal. Without this, exactly
        # the alerts that matter (unit failures) are the ones that fail
        # to deliver.
        ntfy_body="$(printf '%s' "$body" | ${pkgs.coreutils}/bin/head -c 3500)"
        if [ "''${#body}" -gt 3500 ]; then
          ntfy_body="$(printf '%s\n%s' "$ntfy_body" "[truncated; full alert in the NAS journal]")"
        fi

        ${pkgs.curl}/bin/curl \
          --fail \
          --silent \
          --show-error \
          --max-time 10 \
          -H "Title: $subject" \
          -H ${lib.escapeShellArg "Priority: ${ntfyPriority}"} \
          --data-binary "$ntfy_body" \
          ${lib.escapeShellArg ntfyUrl} >/dev/null \
          || {
            ${pkgs.util-linux}/bin/logger -t nas-health-alert -- "failed to send ntfy alert"
            exit 1
          }
  '';

  alertFailedUnit = pkgs.writeShellScript "nas-health-alert-failed-unit" ''
    set -euo pipefail

    unit="''${1:-unknown-unit}"

    # Hourly watchdogs re-fail every run while one backup stays stale, which
    # sent 24 identical pushes a day. Fingerprint this run's own output,
    # minus OK lines and numbers (ages, dates, PIDs) but keeping exit codes
    # (status=N, code N), and skip the push when it matches the last alert
    # for this unit within the repeat window. Any new or different failure
    # line changes the fingerprint and alerts. If the journal can't be read,
    # always alert and keep no state, so a blind read never hides a failure.
    invocation="$(${pkgs.systemd}/bin/systemctl show -p InvocationID --value "$unit" || true)"
    if [ -n "$invocation" ] && [ -n "''${STATE_DIRECTORY:-}" ] \
      && run_log="$(${pkgs.systemd}/bin/journalctl _SYSTEMD_INVOCATION_ID="$invocation" -o cat --no-pager 2>/dev/null)"; then
      fingerprint="$(
        printf '%s\n' "$run_log" \
          | { ${pkgs.gnugrep}/bin/grep -v '^OK ' || true; } \
          | ${pkgs.gnused}/bin/sed -E 's/(status=[0-9]+|code[ =][0-9]+)|[0-9]+/\1/g' \
          | ${pkgs.coreutils}/bin/sha256sum \
          | ${pkgs.coreutils}/bin/cut -d' ' -f1
      )"
      state="$STATE_DIRECTORY/$unit"
      now="$(${pkgs.coreutils}/bin/date +%s)"
      last_fingerprint=""
      last_sent=0
      if [ -f "$state" ]; then
        read -r last_fingerprint last_sent < "$state" || true
      fi
      if [ "$fingerprint" = "$last_fingerprint" ] \
        && [ $((now - last_sent)) -lt ${toString repeatAlertSeconds} ]; then
        ${pkgs.util-linux}/bin/logger -t nas-health-alert -- \
          "$unit failed again for the same reason; alert suppressed until $((last_sent + ${toString repeatAlertSeconds}))"
        exit 0
      fi
    fi

    {
      echo "Unit failed: $unit"
      echo
      ${pkgs.systemd}/bin/systemctl status --no-pager --full "$unit" || true
      echo
      ${pkgs.systemd}/bin/journalctl -u "$unit" -n 120 --no-pager || true
    } | ${nasHealthAlert}/bin/nas-health-alert -s "NAS unit failed: $unit"

    # Only a delivered alert starts the repeat window; nas-health-alert exits
    # nonzero when ntfy refused it, so set -e skips this.
    if [ -n "''${state:-}" ]; then
      echo "$fingerprint $now" > "$state"
    fi
  '';

  incus = "${config.virtualisation.incus.package}/bin/incus";

  b2BackupWatchdog = pkgs.writeShellScript "nas-b2-backup-watchdog" ''
    set -euo pipefail

    container="docker"
    unit="rclone-b2-backup.service"
    success_stamp="/var/lib/rclone-b2-backup/last-success-epoch"
    max_age_hours=36

    if ! ${incus} info "$container" >/dev/null 2>&1; then
      echo "MISSING B2 backup container: Incus container $container is not reachable"
      exit 1
    fi

    # Keep this aligned with rclone-b2-backup: B2 reads from the replicated
    # NAS mirror, not the live mutable Docker mounts.
    for source in /mnt/tank/backups/ssd/docker/stacks /mnt/tank/backups/ssd/docker/data; do
      if ! ${incus} exec "$container" -- /run/current-system/sw/bin/test -d "$source"; then
        echo "MISSING B2 backup source: $container:$source"
        exit 1
      fi
    done

    ${lib.optionalString (split.enable && split.guestIntegration) ''
      if ! ${incus} exec "$container" -- /run/current-system/sw/bin/docker-b2-volumes-preflight; then
        echo "MISSING or unsafe B2 Docker volumes mirror inside $container"
        exit 1
      fi

    ''}active="$(${incus} exec "$container" -- /run/current-system/sw/bin/systemctl is-active "$unit" || true)"
    if [ "$active" = "active" ] || [ "$active" = "activating" ]; then
      echo "OK B2 backup: $unit is currently running"
      exit 0
    fi

    result="$(${incus} exec "$container" -- /run/current-system/sw/bin/systemctl show "$unit" -p Result --value --no-pager)"
    status="$(${incus} exec "$container" -- /run/current-system/sw/bin/systemctl show "$unit" -p ExecMainStatus --value --no-pager)"

    if [ "$result" != "success" ] || [ "$status" != "0" ]; then
      echo "STALE B2 backup: $unit last result=$result status=$status"
      exit 1
    fi

    last="$(${incus} exec "$container" -- /run/current-system/sw/bin/cat "$success_stamp" 2>/dev/null || true)"

    case "$last" in
      ""|*[!0-9]*)
        echo "STALE B2 backup: $unit has no persisted success marker; run the backup once"
        exit 1
        ;;
    esac

    if [ "$last" -le 0 ]; then
      echo "STALE B2 backup: $unit has an invalid persisted success marker: $last"
      exit 1
    fi

    now="$(${pkgs.coreutils}/bin/date +%s)"
    age_hours=$(( (now - last) / 3600 ))
    timestamp="$(${pkgs.coreutils}/bin/date -d "@$last")"

    if [ "$age_hours" -gt "$max_age_hours" ]; then
      echo "STALE B2 backup: $unit last succeeded at $timestamp, ''${age_hours}h ago; limit is ''${max_age_hours}h"
      exit 1
    fi

    echo "OK B2 backup: $unit last succeeded at $timestamp, ''${age_hours}h ago; limit is ''${max_age_hours}h"
  '';
in
{
  power.ups.upsmon.monitor.cyberpower.system = lib.mkForce "cyberpower@192.168.1.3:3493";

  services.smartd = {
    enable = true;
    autodetect = true;
    # Short weekly plus long monthly. Short tests only scan a few hundred MB,
    # so they passed 21 times in a row while sdf had unreadable sectors at
    # ~15.85 TB; only a long test covers the full surface. Long runs ~30h on a
    # 16 TB drive, hence monthly rather than weekly. Run long tests on the sixth
    # so the monthly scrub can finish and the disks get two full days to cool.
    defaults.autodetected = "-a -o on -S on -s (S/../../7/00|L/../06/./03) -m root -M exec ${nasHealthAlert}/bin/nas-health-alert";
    notifications = {
      mail.enable = false;
      wall.enable = true;
    };
  };

  services.zfs.zed.settings = {
    ZED_EMAIL_ADDR = [ "root" ];
    ZED_EMAIL_PROG = "${nasHealthAlert}/bin/nas-health-alert";
    ZED_EMAIL_OPTS = "-s '@SUBJECT@' @ADDRESS@";
    ZED_NOTIFY_INTERVAL_SECS = 3600;
    # Verbose makes zed notify on every clean scrub/resilver finish; off means
    # scrub_finish only alerts when the pool has errors. Faults, state changes,
    # and checksum/data errors alert regardless of this setting.
    ZED_NOTIFY_VERBOSE = false;
  };

  services.netdata = {
    enable = true;
    package = pkgs.netdataCloud;
    enableAnalyticsReporting = false;
    extraNdsudoPackages = with pkgs; [
      nvme-cli
      smartmontools
    ];
    # Keep localhost for SSH tunnels, and bind the NAS LAN address so the
    # Docker/Traefik host can proxy the Netdata dashboard.
    config.web."bind to" = "127.0.0.1 192.168.1.4";
  };

  # br0 must own the LAN address before Netdata binds its listener.
  systemd.services.netdata = {
    wants = [ "systemd-networkd-wait-online@br0.service" ];
    after = [ "systemd-networkd-wait-online@br0.service" ];
  };

  services.prometheus.exporters = {
    node = {
      enable = true;
      enabledCollectors = [ "systemd" ];
    };
    smartctl = {
      enable = true;
      maxInterval = "60s";
    };
    zfs = {
      enable = true;
      pools = [
        "ssd"
        "tank"
      ];
    };
    nut = {
      enable = true;
      nutServer = "192.168.1.3";
    };
  };

  systemd.services."nas-health-alert@" = {
    description = "Send NAS health alert for failed unit %i";
    serviceConfig = {
      Type = "oneshot";
      # Keep systemd's escaped instance intact. %I unescapes hyphens into
      # slashes and turns nas-replicate-hp.service into a nonexistent unit.
      ExecStart = "${alertFailedUnit} %i";
      # Shared by every instance; one fingerprint file per failed unit.
      StateDirectory = "nas-health-alert";
    };
  };

  systemd.services.nas-b2-backup-watchdog = {
    description = "Check Backblaze B2 rclone backup freshness";
    after = [ "incus.service" ];
    unitConfig.OnFailure = [ "nas-health-alert@%n.service" ];
    script = ''
      exec ${b2BackupWatchdog}
    '';
    serviceConfig = {
      Type = "oneshot";
      User = "root";
    };
  };

  systemd.timers.nas-b2-backup-watchdog = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "hourly";
      Persistent = true;
      RandomizedDelaySec = "10m";
    };
  };

  systemd.services.comin-watchdog = lib.mkIf config.services.comin.enable {
    unitConfig.OnFailure = [ "nas-health-alert@%n.service" ];
  };

  # Dead man's switch. Everything above alerts on failure, but nothing alerts
  # on absence: if the whole NAS hangs, no OnFailure ever fires, and both the
  # Grafana stack and ntfy (on docker-lxc) run in Incus containers on this host,
  # inside the same failure domain. An external healthchecks-style service
  # alerts when these pings stop arriving. There is deliberately no OnFailure
  # here: detecting missed pings is the external service's job, and a local
  # alert on transient egress failure would only add noise.
  #
  # The private ping URL is installed manually (mode 0600), like the
  # replication keys; the unit skips until the file exists:
  #   echo 'https://hc-ping.com/<uuid>' | sudo install -m 0600 /dev/stdin ${heartbeatUrlFile}
  systemd.services.nas-heartbeat = {
    description = "Ping external dead-man's-switch URL";
    unitConfig.ConditionPathExists = heartbeatUrlFile;
    script = ''
      url="$(${pkgs.coreutils}/bin/cat ${heartbeatUrlFile})"
      ${pkgs.curl}/bin/curl \
        --fail \
        --silent \
        --show-error \
        --max-time 10 \
        --retry 2 \
        --output /dev/null \
        "$url"
    '';
    serviceConfig.Type = "oneshot";
  };

  systemd.timers.nas-heartbeat = {
    wantedBy = [ "timers.target" ];
    timerConfig.OnCalendar = "*:0/5";
  };

  environment.systemPackages = [ nasHealthAlert ];
}
