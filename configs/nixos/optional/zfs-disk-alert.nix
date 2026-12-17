# ntfy alert when a ZFS pool runs low on space.
#
# On 2026-10-05 hetzner-matrix's pool filled up while Tuwunel was writing,
# which left a torn WAL record that hung every later startup until the
# database was restored from a snapshot. This timer warns well before that
# point.
#
# ntfy delivery needs tailnet access to docker:8089 (Headscale ACL:
# /opt/stacks/headscale/acl.json). Failed sends are logged. Run
# `disk-space-alert-test` to test delivery for each imported pool.
{
  config,
  pkgs,
  ...
}:

let
  zfs = config.boot.zfs.package;
  ntfyUrl = "http://100.64.0.28:8089/homelab";
  # Only critical alerts repeat; warnings and recoveries are transitions.
  repeatSeconds = 6 * 3600;

  diskAlert = pkgs.writeShellScript "disk-space-alert" ''
    set -euo pipefail

    gib=$((1024 * 1024 * 1024))
    now="$(${pkgs.coreutils}/bin/date +%s)"
    pools="$(${zfs}/bin/zpool list -Hp -o name,size,free)"
    test_status=0

    while read -r pool total avail; do
      [ -n "$pool" ] || continue
      used_pct=$(((total - avail) * 100 / total))
      free_gib="$(${pkgs.gawk}/bin/awk -v a="$avail" -v g="$gib" 'BEGIN { printf "%.1f", a / g }')"
      total_gib="$(${pkgs.gawk}/bin/awk -v a="$total" -v g="$gib" 'BEGIN { printf "%.0f", a / g }')"

      state="$STATE_DIRECTORY/pool-$pool"
      last_level=ok
      last_sent=0
      if [ -f "$state" ]; then
        read -r last_level last_sent < "$state" || true
      fi

      # Leave headroom for ZFS allocation as pools fill up. Recover two
      # percentage points below each threshold to avoid alert flapping.
      warn_limit=80
      crit_limit=90
      if [ "$last_level" = crit ]; then
        crit_limit=88
      fi
      if [ "$last_level" != ok ]; then
        warn_limit=78
      fi

      if [ "$used_pct" -ge "$crit_limit" ]; then
        level=crit
      elif [ "$used_pct" -ge "$warn_limit" ]; then
        level=warn
      else
        level=ok
      fi

      summary="$pool: $free_gib GiB free of $total_gib GiB ($used_pct% used)"
      echo "$summary, level=$level"

      if [ "''${1:-}" = "--test" ]; then
        title="TEST: ${config.networking.hostName}: $pool disk alert"
        priority=default
        tags=test_tube
      elif [ "$level" != "$last_level" ] || { [ "$level" = crit ] && [ $((now - last_sent)) -ge ${toString repeatSeconds} ]; }; then
        case "$level" in
          crit) title="${config.networking.hostName}: $pool almost full"; priority=urgent; tags=rotating_light ;;
          warn) title="${config.networking.hostName}: $pool space low"; priority=high; tags=warning ;;
          ok) title="${config.networking.hostName}: $pool space recovered"; priority=low; tags=white_check_mark ;;
        esac
      else
        continue
      fi

      body="$(printf '%s\n\n%s\n' "$summary" \
        "$(${zfs}/bin/zfs list -o name,used,usedbysnapshots,avail -d 1 "$pool")")"
      if ${pkgs.curl}/bin/curl --fail --silent --show-error --max-time 10 \
        -H "Title: $title" -H "Priority: $priority" -H "Tags: $tags" \
        --data-binary "''${body:0:3500}" ${ntfyUrl} >/dev/null; then
        [ "''${1:-}" = "--test" ] || echo "$level $now" > "$state"
      else
        echo "$pool: failed to send ntfy alert" >&2
        [ "''${1:-}" != "--test" ] || test_status=1
      fi
    done <<< "$pools"
    exit "$test_status"
  '';
in
{
  environment.systemPackages = [
    (pkgs.writeShellScriptBin "disk-space-alert-test" ''
      exec ${pkgs.systemd}/bin/systemd-run --wait --collect --property=StateDirectory=disk-space-alert ${diskAlert} --test
    '')
  ];

  systemd.services.disk-space-alert = {
    description = "ntfy alert when an imported ZFS pool runs low on space";
    wants = [ "zfs.target" ];
    after = [ "zfs.target" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = diskAlert;
      StateDirectory = "disk-space-alert";
    };
  };

  systemd.timers.disk-space-alert = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*:0/10";
      Persistent = true;
    };
  };
}
