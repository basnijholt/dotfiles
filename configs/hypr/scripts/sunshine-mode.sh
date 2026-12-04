#!/usr/bin/env bash
set -euo pipefail

# Sunshine's user service may not inherit the graphical session variables.
if [[ -z "${XDG_RUNTIME_DIR:-}" ]]; then
  export XDG_RUNTIME_DIR="/run/user/$UID"
fi
if [[ -z "${DBUS_SESSION_BUS_ADDRESS:-}" ]]; then
  export DBUS_SESSION_BUS_ADDRESS="unix:path=$XDG_RUNTIME_DIR/bus"
fi

hypr_active() {
  hyprctl monitors -j 2>/dev/null | jq -e 'type == "array"' >/dev/null 2>&1
}

find_hypr_session() {
  local instance
  if [[ -n "${HYPRLAND_INSTANCE_SIGNATURE:-}" ]] && hypr_active; then
    return 0
  fi
  for instance in "$XDG_RUNTIME_DIR"/hypr/*; do
    [[ -S "$instance/.socket.sock" ]] || continue
    if HYPRLAND_INSTANCE_SIGNATURE="${instance##*/}" hypr_active; then
      export HYPRLAND_INSTANCE_SIGNATURE="${instance##*/}"
      return 0
    fi
  done
  return 1
}

mutter_bus=org.gnome.Mutter.DisplayConfig
mutter_path=/org/gnome/Mutter/DisplayConfig

gnome_active() {
  local desktop="${XDG_CURRENT_DESKTOP:-}" owner
  # The startup hook must not assume GNOME is already running from its desktop name.
  [[ $1 != wake && ":${desktop,,}:" == *:gnome:* ]] && return 0
  owner=$(gdbus call --session --timeout 1 --dest org.freedesktop.DBus \
    --object-path /org/freedesktop/DBus --method org.freedesktop.DBus.NameHasOwner \
    "$mutter_bus" 2>/dev/null) && [[ $owner == '(true,)' ]]
}

real_output="${HYPR_REAL_OUTPUT:-DP-1}"
dummy_output="${HYPR_DUMMY_OUTPUT:-HDMI-A-1}"
drm_connector="${SUNSHINE_DRM_CONNECTOR:-$dummy_output}"
drm_dir="${SUNSHINE_DRM_SYSFS_DIR:-/sys/class/drm}"
# "auto" places the dummy plug next to the real output so they never overlap.
dummy_rule="${HYPR_DUMMY_RULE:-${dummy_output},3840x2160@60,auto,1}"
enable_timeout="${SUNSHINE_MODE_TIMEOUT:-10}"
# Must be a numbered workspace: stop's move-back filter and the SUPER+0
# keybind both rely on it, so stray windows stay reachable after a stream.
stream_workspace="${SUNSHINE_MODE_WORKSPACE:-10}"

usage() {
  cat <<EOF
Usage: ${0##*/} wake|start|stop|status

Streaming-driven display switching for Sunshine on Hyprland and GNOME Wayland.
Set SUNSHINE_MODE_BACKEND=hypr or gnome to override session detection.

On Hyprland, ${real_output} is the desktop output; the ${dummy_output} dummy plug is
enabled only while a Sunshine session is active:

  start   Enable ${dummy_output} (${dummy_rule#"${dummy_output}",}) and wait
          until Hyprland reports it active, then focus workspace
          ${stream_workspace} on it so windows launched by Sunshine apps
          (e.g. Steam Big Picture) open on the captured output.
          ${real_output} stays enabled.
  stop    Move any workspaces off ${dummy_output} back to ${real_output},
          then disable ${dummy_output}.
  status  Print 'streaming' if ${dummy_output} is active, 'normal' otherwise.

On GNOME, start wakes the displays, inhibits idle, saves the real output's
mode and scale when active, and switches to just the dummy plug
(${GNOME_DUMMY_OUTPUT:-HDMI-1}) at scale 1. Stop restores the real output
(${GNOME_REAL_OUTPUT:-DP-1}) if connected, using the saved settings if needed.
Status reports whether the dummy is active.
The Sunshine service runs wake before startup to wake GNOME displays without
unlocking the session. Wake is a no-op without an active GNOME compositor.

Wired into sunshine.conf as:
  global_prep_cmd do   -> start (before capture begins)
  global_prep_cmd undo -> stop  (after the session ends)
EOF
}

output_active() {
  local output="$1"

  hyprctl monitors -j | jq -e --arg output "$output" '
    any(.[]; .name == $output and (.disabled | not))
  ' >/dev/null
}

start_streaming() {
  local deadline=$((SECONDS + enable_timeout))

  hyprctl keyword monitor "$dummy_rule" >/dev/null

  until output_active "$dummy_output"; do
    if ((SECONDS >= deadline)); then
      printf '%s did not become active within %ss\n' \
        "$dummy_output" "$enable_timeout" >&2
      return 1
    fi
    sleep 0.2
  done

  # Sunshine's app commands spawn windows on the focused monitor, so park
  # focus on the stream workspace of the captured output before returning.
  # Order matters: the move is a no-op when the workspace doesn't exist yet,
  # and "workspace" creates missing workspaces on the focused monitor.
  hyprctl dispatch moveworkspacetomonitor "$stream_workspace $dummy_output" >/dev/null || true
  hyprctl dispatch focusmonitor "$dummy_output" >/dev/null || true
  hyprctl dispatch workspace "$stream_workspace" >/dev/null || true
}

stop_streaming() {
  hyprctl workspaces -j \
    | jq -r --arg monitor "$dummy_output" '
        .[]
        | select(.monitor == $monitor and .id > 0)
        | .name
      ' \
    | while IFS= read -r workspace; do
        [[ -n "$workspace" ]] || continue
        hyprctl dispatch moveworkspacetomonitor "$workspace $real_output" >/dev/null || true
      done

  # Never disable the dummy when it is the only active output; Hyprland would
  # be left without any usable monitor.
  if output_active "$real_output"; then
    hyprctl keyword monitor "${dummy_output},disable" >/dev/null
    hyprctl dispatch focusmonitor "$real_output" >/dev/null || true
  else
    printf '%s is not active; leaving %s enabled\n' \
      "$real_output" "$dummy_output" >&2
  fi
}

status() {
  if output_active "$dummy_output"; then
    printf 'streaming\n'
  else
    printf 'normal\n'
  fi
}

gnome_real="${GNOME_REAL_OUTPUT:-DP-1}"
gnome_dummy="${GNOME_DUMMY_OUTPUT:-HDMI-1}"
gnome_default_mode="${GNOME_DUMMY_DEFAULT_MODE:-3840x2160@60.000}"
gnome_state_file="${SUNSHINE_GNOME_STATE_FILE:-$XDG_RUNTIME_DIR/sunshine-gnome-real.state}"
gnome_mode_re='^[1-9][0-9]*x[1-9][0-9]*i?@[0-9]+([.][0-9]+)?([+]vrr)?$'
inhibit_unit=sunshine-idle-inhibit

find_gdctl() {
  if [[ -n "${GNOME_GDCTL:-}" ]]; then
    command -v -- "$GNOME_GDCTL"
    return
  fi
  command -v gdctl && return 0

  # NixOS wraps gnome-shell, so its process comm need not be "gnome-shell".
  local pid mutter candidate
  while IFS= read -r pid; do
    while IFS= read -r mutter; do
      if [[ -x "$mutter/bin/gdctl" ]]; then
        printf '%s\n' "$mutter/bin/gdctl"
        return 0
      fi
    done < <(grep -oE '/nix/store/[^/ ]+-mutter-[^/ ]+' "/proc/$pid/maps" 2>/dev/null)
  done < <(pgrep -u "$UID" -f '/bin/gnome-shell( |$)')

  # Nix normalizes store mtimes, so pick the latest installed version by name.
  for candidate in /nix/store/*-mutter-*/bin/gdctl; do
    [[ -x "$candidate" ]] || continue
    mutter="${candidate%/bin/gdctl}"
    printf '%s\t%s\n' "${mutter##*-mutter-}" "$candidate"
  done | sort -k1,1V | tail -n 1 | cut -f 2
}

# gdctl shows current (or preferred) modes on physical monitors, but scale and
# whether an output is active come from its logical monitor. Strip tree glyphs
# before comparing connector names so e.g. HDMI-10 never matches HDMI-1.
gnome_monitor_state() {
  LC_ALL=C awk -v output="$1" -v mode_re="$gnome_mode_re" '
    { sub(/^[^[:alnum:]]+/, "") }
    /^Logical monitors:$/ { logical = 1; next }
    !logical && $1 == "Monitor" {
      target = ($2 == output)
      if (target) connected = 1
    }
    !logical && target && $0 ~ mode_re { mode = $0 }
    logical && /^Logical monitor #/ { scale = "" }
    logical && $1 == "Scale:" { scale = $2 }
    logical && $1 == output { active = 1; output_scale = scale }
    END {
      printf "%d %d %s %s\n", connected, active, mode ? mode : "-", output_scale ? output_scale : "1"
    }
  '
}

gnome_dummy_mode() {
  local mode="${GNOME_DUMMY_MODE:-}"
  if [[ -z "$mode" && -n "${SUNSHINE_CLIENT_WIDTH:-}" &&
        -n "${SUNSHINE_CLIENT_HEIGHT:-}" && -n "${SUNSHINE_CLIENT_FPS:-}" ]]; then
    mode=$("$gdctl" show -m | LC_ALL=C awk -v output="$gnome_dummy" \
      -v size="${SUNSHINE_CLIENT_WIDTH}x${SUNSHINE_CLIENT_HEIGHT}" \
      -v fps="$SUNSHINE_CLIENT_FPS" '
        { sub(/^[^[:alnum:]]+/, "") }
        /^Logical monitors:$/ { logical = 1 }
        !logical && $1 == "Monitor" { target = ($2 == output) }
        !logical && target && /^[0-9]+x[0-9]+@[0-9]+([.][0-9]+)?([+]vrr)?$/ {
          if (fps !~ /^[0-9]+([.][0-9]+)?$/) next
          split($0, mode, "@")
          if (mode[1] != size) next
          delta = mode[2] - fps
          if (delta < 0) delta = -delta
          if (delta <= 1.5 && (!best || delta < closest)) {
            best = $0
            closest = delta
          }
        }
        END { if (best) print best }
      ') || mode=
  fi
  printf '%s\n' "${mode:-$gnome_default_mode}"
}

# If the kernel exposes enabled state, at least one supplied connector must be on.
drm_enabled() {
  local path found=0
  for path in "$@"; do
    [[ -e "$path" ]] || continue
    found=1
    [[ $(<"$path") == enabled ]] && return 0
  done
  ((found == 0))
}

gnome_power_save_mode() {
  local timeout="$1" method="$2"
  shift 2
  gdbus call --session --timeout "$timeout" --dest "$mutter_bus" \
    --object-path "$mutter_path" --method "org.freedesktop.DBus.Properties.$method" \
    "$mutter_bus" PowerSaveMode "$@"
}

gnome_wait_for_power() {
  local power remaining deadline=$((SECONDS + 3))
  while (( (remaining = deadline - SECONDS) > 0 )); do
    power=$(gnome_power_save_mode "$remaining" Get 2>/dev/null) || return 1
    [[ $power == '(<0>,)' ]] && drm_enabled "$@" && return 0
    sleep 0.2
  done
  return 1
}

gnome_wake() {
  gnome_power_save_mode 3 Set '<int32 0>' >/dev/null || return
  if ! gnome_wait_for_power "$drm_dir"/card*-*/enabled; then
    printf 'GNOME displays did not wake (Mutter and DRM) within 3s\n' >&2
    return 1
  fi
}

# On this auto-login gaming PC, a paired Moonlight client with only an Xbox controller
# cannot type a password. Clear GNOME's lock shield so KMS can stream Steam Big Picture.
gnome_unlock_and_wake() {
  gnome_power_save_mode 3 Set '<int32 0>' >/dev/null 2>&1 || true
  gdbus call --session --timeout 3 --dest org.gnome.ScreenSaver \
    --object-path /org/gnome/ScreenSaver --method org.gnome.ScreenSaver.SetActive \
    false >/dev/null 2>&1 || true
  gnome_wait_for_power || true
}

gnome_wait_for_dummy() {
  local state active remaining deadline=$((SECONDS + enable_timeout))
  while (( (remaining = deadline - SECONDS) > 0 )); do
    if state=$(timeout "$remaining" "$gdctl" show | gnome_monitor_state "$gnome_dummy"); then
      read -r _ active _ <<<"$state"
      if [[ $active == 1 ]] && drm_enabled "$drm_dir"/card*-"$drm_connector"/enabled; then
        return 0
      fi
    fi
    sleep 0.2
  done
  printf '%s did not become active (Mutter and DRM) within %ss\n' "$gnome_dummy" "$enable_timeout" >&2
  return 1
}

gnome_save_real_state() {
  local tmp
  mkdir -p -- "$(dirname -- "$gnome_state_file")" || return
  tmp=$(mktemp -- "$gnome_state_file.XXXXXX") || return
  # Rename within the same directory so readers never see a partial state file.
  if printf '%s %s\n' "$1" "$2" >"$tmp" && mv -fT -- "$tmp" "$gnome_state_file"; then
    return 0
  fi
  rm -f -- "$tmp"
  return 1
}

gnome_configure() {
  local action="$1" state connected active mode scale
  state=$("$gdctl" show | gnome_monitor_state "$gnome_real") || return
  read -r connected active mode scale <<<"$state"

  if [[ $action == start ]]; then
    if [[ $active == 1 ]] && ! gnome_save_real_state "$mode" "$scale"; then
      printf 'Could not save GNOME display state to %s\n' "$gnome_state_file" >&2
      return 1
    fi
    # The dummy must be alone: a fractional-scaled real monitor makes XWayland
    # render the dummy at a higher scale even though it is configured at 1x.
    "$gdctl" set -l logical -L -M "$gnome_dummy" --mode "$(gnome_dummy_mode)" --scale 1 --primary >/dev/null
    return
  fi

  if [[ $connected != 1 ]]; then
    printf '%s is not connected; leaving %s enabled\n' "$gnome_real" "$gnome_dummy" >&2
    return 0
  fi

  local saved_mode saved_scale extra
  if [[ $active == 0 && -f "$gnome_state_file" ]] &&
     read -r saved_mode saved_scale extra <"$gnome_state_file" &&
     [[ -z $extra && ( $saved_mode == - || $saved_mode =~ $gnome_mode_re ) &&
        $saved_scale =~ ^[0-9]+([.][0-9]+)?$ && $saved_scale == *[1-9]* ]]; then
    # '-' means the snapshot had no mode; keep the physical-mode fallback.
    [[ $saved_mode == - ]] || mode=$saved_mode
    scale=$saved_scale
  fi

  local -a layout=(-L -M "$gnome_real")
  # With no parsed mode, gdctl chooses the monitor's preferred mode.
  [[ $mode == - ]] || layout+=(--mode "$mode")
  "$gdctl" set -l logical "${layout[@]}" --scale "$scale" --primary >/dev/null || return
  rm -f -- "$gnome_state_file"
}

gnome_stop_inhibitor() {
  systemctl --user stop "$inhibit_unit.service" >/dev/null 2>&1 || true
}

gnome_start() {
  local started_inhibitor=0
  gnome_unlock_and_wake
  if ! systemctl --user is-active --quiet "$inhibit_unit.service" 2>/dev/null; then
    if systemd-run --user --unit="$inhibit_unit" --collect gnome-session-inhibit \
      --inhibit idle --reason "Sunshine streaming" sleep infinity </dev/null >/dev/null 2>&1; then
      started_inhibitor=1
    else
      printf 'Could not start %s.service; GNOME may blank the display while streaming\n' "$inhibit_unit" >&2
    fi
  fi

  # A failed prep command may not get a matching Sunshine undo call.
  if gnome_configure start; then
    gnome_wait_for_dummy && return 0
    gnome_configure stop >/dev/null 2>&1 || true
  fi
  if ((started_inhibitor)); then
    gnome_stop_inhibitor
  fi
  return 1
}

gnome_mode() {
  local gdctl state active
  [[ $1 != stop ]] || gnome_stop_inhibitor
  if ! gdctl=$(find_gdctl) || [[ -z "$gdctl" ]]; then
    printf 'GNOME display control requires gdctl (or set GNOME_GDCTL)\n' >&2
    return 1
  fi
  case "$1" in
    start) gnome_start ;;
    stop) gnome_configure stop ;;
    status)
      state=$("$gdctl" show | gnome_monitor_state "$gnome_dummy")
      read -r _ active _ <<<"$state"
      if [[ $active == 1 ]]; then
        printf 'streaming\n'
      else
        printf 'normal\n'
      fi
      ;;
  esac
}

case "${1:-}" in
  wake|start|stop|status) ;;
  -h|--help) usage; exit 0 ;;
  *) usage >&2; exit 2 ;;
esac

backend="${SUNSHINE_MODE_BACKEND:-}"
case "$backend" in
  hypr) find_hypr_session || true ;;
  gnome) ;;
  '')
    if find_hypr_session; then
      backend=hypr
    elif gnome_active "$1"; then
      backend=gnome
    elif [[ $1 == wake ]]; then
      exit 0
    else
      printf 'No active Hyprland or GNOME session found\n' >&2
      exit 1
    fi
    ;;
  *) printf 'Invalid SUNSHINE_MODE_BACKEND: %s (expected hypr or gnome)\n' "$backend" >&2; exit 2 ;;
esac

case "$backend:$1" in
  gnome:wake) gnome_wake ;;
  gnome:*) gnome_mode "$1" ;;
  hypr:wake) ;;
  hypr:start) start_streaming ;;
  hypr:stop) stop_streaming ;;
  hypr:status) status ;;
esac
