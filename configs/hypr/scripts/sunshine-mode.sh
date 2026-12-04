#!/usr/bin/env bash
set -euo pipefail

# Sunshine's user service may not inherit the graphical session variables.
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$UID}"
export DBUS_SESSION_BUS_ADDRESS="${DBUS_SESSION_BUS_ADDRESS:-unix:path=$XDG_RUNTIME_DIR/bus}"
real_output="${HYPR_REAL_OUTPUT:-DP-1}"
dummy_output="${HYPR_DUMMY_OUTPUT:-HDMI-A-1}"
dummy_rule="${HYPR_DUMMY_RULE:-${dummy_output},3840x2160@60,auto,1}"
enable_timeout="${SUNSHINE_MODE_TIMEOUT:-10}"
stream_workspace="${SUNSHINE_MODE_WORKSPACE:-10}" # Numbered workspace, reachable via SUPER+0.
gnome_real="${GNOME_REAL_OUTPUT:-DP-1}"
gnome_dummy="${GNOME_DUMMY_OUTPUT:-HDMI-1}"
gnome_dummy_mode="${GNOME_DUMMY_MODE:-3840x2160@60.000}"
gnome_state_file="${SUNSHINE_GNOME_STATE_FILE:-$XDG_RUNTIME_DIR/sunshine-gnome-real.state}"
gaming_mode_stamp="${SUNSHINE_GAMING_MODE_STAMP:-$XDG_RUNTIME_DIR/sunshine-gaming-mode.active}"
gnome_mode_re='^[1-9][0-9]*x[1-9][0-9]*i?@[0-9]+([.][0-9]+)?([+]vrr)?$'
drm_dir="${SUNSHINE_DRM_SYSFS_DIR:-/sys/class/drm}"
drm_connector="${SUNSHINE_DRM_CONNECTOR:-$dummy_output}"
mutter_bus=org.gnome.Mutter.DisplayConfig
inhibit_unit=sunshine-idle-inhibit

usage() {
  cat <<EOF
Usage: ${0##*/} wake|start|stop|status
Set SUNSHINE_MODE_BACKEND=hypr or gnome to override session detection.
  wake    Wake GNOME displays for KMS probing without unlocking the session.
  start   On GNOME, save ${gnome_real}'s mode and scale and switch to ${gnome_dummy} only.
          On Hyprland, enable ${dummy_output} and focus stream workspace ${stream_workspace}.
          Turn on gaming-mode if installed.
  stop    Restore the normal desktop and disable the dummy if the real output is available.
          Turn off gaming-mode if this stream attempted to enable it.
  status  Print 'streaming' if the dummy output is active, 'normal' otherwise.
EOF
}

gaming_mode_on() {
  if ! command -v gaming-mode >/dev/null 2>&1; then
    return 0
  fi
  if mkdir -p -- "$(dirname -- "$gaming_mode_stamp")" && : >"$gaming_mode_stamp" && gaming-mode on >&2; then
    return 0
  fi
  printf 'Warning: gaming-mode on failed\n' >&2
}

gaming_mode_off() {
  if [[ ! -f $gaming_mode_stamp ]]; then
    return 0
  fi
  if ! command -v gaming-mode >/dev/null 2>&1 || gaming-mode off >&2; then
    rm -f -- "$gaming_mode_stamp" || true
  else
    printf 'Warning: gaming-mode off failed\n' >&2
  fi
}

hypr_active() { hyprctl monitors -j 2>/dev/null | jq -e 'type == "array"' >/dev/null 2>&1; }
find_hypr_session() {
  local instance
  [[ -n ${HYPRLAND_INSTANCE_SIGNATURE:-} ]] && hypr_active && return 0
  for instance in "$XDG_RUNTIME_DIR"/hypr/*; do
    [[ -S "$instance/.socket.sock" ]] || continue
    if HYPRLAND_INSTANCE_SIGNATURE="${instance##*/}" hypr_active; then
      export HYPRLAND_INSTANCE_SIGNATURE="${instance##*/}"
      return 0
    fi
  done
  return 1
}

output_active() {
  hyprctl monitors -j | jq -e --arg output "$1" 'any(.[]; .name == $output and (.disabled | not))' >/dev/null
}

start_streaming() {
  local deadline=$((SECONDS + enable_timeout))
  hyprctl keyword monitor "$dummy_rule" >/dev/null
  until output_active "$dummy_output"; do
    if ((SECONDS >= deadline)); then
      printf '%s did not become active within %ss\n' "$dummy_output" "$enable_timeout" >&2
      return 1
    fi
    sleep 0.2
  done
  # Sunshine's apps open on the focused output. Move the workspace if it exists,
  # then focus the output before switching to (or creating) that workspace.
  hyprctl dispatch moveworkspacetomonitor "$stream_workspace $dummy_output" >/dev/null || true
  hyprctl dispatch focusmonitor "$dummy_output" >/dev/null || true
  hyprctl dispatch workspace "$stream_workspace" >/dev/null || true
}

stop_streaming() {
  hyprctl workspaces -j | jq -r --arg monitor "$dummy_output" '.[] | select(.monitor == $monitor and .id > 0) | .name' |
    while IFS= read -r workspace; do
      [[ -n "$workspace" ]] || continue
      hyprctl dispatch moveworkspacetomonitor "$workspace $real_output" >/dev/null || true
    done
  # Don't disable the only active output.
  if output_active "$real_output"; then
    hyprctl keyword monitor "${dummy_output},disable" >/dev/null
    hyprctl dispatch focusmonitor "$real_output" >/dev/null || true
  else
    printf '%s is not active; leaving %s enabled\n' "$real_output" "$dummy_output" >&2
  fi
}

status() {
  if output_active "$dummy_output"; then printf 'streaming\n'; else printf 'normal\n'; fi
}

gnome_active() {
  local desktop="${XDG_CURRENT_DESKTOP:-}"
  # A stale desktop name isn't sufficient for the service startup hook.
  [[ $1 != wake && ":${desktop,,}:" == *:gnome:* ]] ||
    [[ $(gdbus call --session --timeout 1 --dest org.freedesktop.DBus --object-path /org/freedesktop/DBus \
      --method org.freedesktop.DBus.NameHasOwner "$mutter_bus" 2>/dev/null) == '(true,)' ]]
}

# Parse connected/active/mode/scale; only logical monitors have a live scale.
gnome_monitor() {
  LC_ALL=C awk -v name="$1" -v mode_re="$gnome_mode_re" '
    { sub(/^[^[:alnum:]]+/, "") }
    /^Logical monitors:$/ { logical = 1 }
    !logical && $1 == "Monitor" { target = ($2 == name); if (target) connected = 1 }
    !logical && target && $0 ~ mode_re { mode = $0 }
    logical && /^Logical monitor #/ { scale = "" }
    logical && $1 == "Scale:" { scale = $2 }
    logical && $1 == name { active = 1; live_scale = scale }
    END { printf "%d %d %s %s\n", connected, active, mode ? mode : "-", live_scale ? live_scale : "1" }
  '
}

drm_enabled() {
  local path found=0
  for path; do
    if [[ ! -e $path ]]; then
      continue
    fi
    found=1
    if [[ $(<"$path") == enabled ]]; then
      return 0
    fi
  done
  ((found == 0)) # Skip this check if there are no sysfs files.
}

gnome_wake() {
  local action="$1" deadline remaining power
  local -a dbus=(gdbus call --session --dest "$mutter_bus" --object-path /org/gnome/Mutter/DisplayConfig)
  if ! "${dbus[@]}" --timeout 3 --method org.freedesktop.DBus.Properties.Set "$mutter_bus" PowerSaveMode '<int32 0>' >/dev/null &&
    [[ $action != start ]]; then
    return 1
  fi
  if [[ $action == start ]]; then
    # Only a paired client starting a stream clears the lock shield: an Xbox
    # controller on this auto-login PC can't type a password into GNOME.
    gdbus call --session --timeout 3 --dest org.gnome.ScreenSaver --object-path /org/gnome/ScreenSaver \
      --method org.gnome.ScreenSaver.SetActive false >/dev/null || true
  fi
  deadline=$((SECONDS + 3))
  while (( (remaining = deadline - SECONDS) > 0 )); do
    power=$("${dbus[@]}" --timeout "$remaining" --method org.freedesktop.DBus.Properties.Get "$mutter_bus" PowerSaveMode) || break
    if [[ $power == '(<0>,)' ]] && { [[ $action == start ]] || drm_enabled "$drm_dir"/card*-*/enabled; }; then
      return 0
    fi
    sleep 0.2
  done
  printf 'GNOME displays did not wake (Mutter and DRM) within 3s\n' >&2
  return 1
}

valid_saved_state() {
  local mode="$1" scale="$2" extra="$3"
  [[ -z $extra && ( $mode == - || $mode =~ $gnome_mode_re ) &&
    $scale =~ ^[0-9]+([.][0-9]+)?$ && $scale == *[1-9]* ]]
}

# Restore the desktop after either a stop or a failed start.
gnome_stop() {
  local state connected active mode scale saved_mode saved_scale extra
  state=$("$gdctl" show | gnome_monitor "$gnome_real") || return
  read -r connected active mode scale <<<"$state"
  if [[ $connected != 1 ]]; then
    printf '%s is not connected; leaving %s enabled\n' "$gnome_real" "$gnome_dummy" >&2
    return 0
  fi
  if [[ $active == 0 && -f "$gnome_state_file" ]] &&
    read -r saved_mode saved_scale extra <"$gnome_state_file" && valid_saved_state "$saved_mode" "$saved_scale" "$extra"; then
    if [[ $saved_mode != - ]]; then
      mode=$saved_mode
    fi
    scale=$saved_scale
  fi
  local -a args=(-L -M "$gnome_real")
  if [[ $mode != - ]]; then
    args+=(--mode "$mode") # Otherwise Mutter picks the preferred mode.
  fi
  "$gdctl" set -l logical "${args[@]}" --scale "$scale" --primary >/dev/null && rm -f -- "$gnome_state_file"
}

gnome_start() {
  local state active mode scale tmp deadline remaining started_inhibitor=0
  gnome_wake start 2>/dev/null || true
  state=$("$gdctl" show | gnome_monitor "$gnome_real") || return
  read -r _ active mode scale <<<"$state"
  if [[ $active == 1 ]]; then
    # Save atomically and only while the desktop still has a live mode and scale.
    mkdir -p -- "$(dirname -- "$gnome_state_file")" || return
    tmp=$(mktemp -- "$gnome_state_file.XXXXXX") || return
    if ! { printf '%s %s\n' "$mode" "$scale" >"$tmp" && mv -fT -- "$tmp" "$gnome_state_file"; }; then
      rm -f -- "$tmp"
      return 1
    fi
  fi
  if ! systemctl --user is-active --quiet "$inhibit_unit.service" 2>/dev/null; then
    if systemd-run --user --unit="$inhibit_unit" --collect gnome-session-inhibit \
      --inhibit idle --reason "Sunshine streaming" sleep infinity </dev/null >/dev/null 2>&1; then
      started_inhibitor=1
    else
      printf 'Could not start %s.service; GNOME may blank the display while streaming\n' "$inhibit_unit" >&2
    fi
  fi
  # Leaving the fractional-scale desktop enabled upscales XWayland on the dummy.
  if "$gdctl" set -l logical -L -M "$gnome_dummy" --mode "$gnome_dummy_mode" --scale 1 --primary >/dev/null; then
    deadline=$((SECONDS + enable_timeout))
    while (( (remaining = deadline - SECONDS) > 0 )); do
      if state=$(timeout "$remaining" "$gdctl" show | gnome_monitor "$gnome_dummy"); then
        read -r _ active _ <<<"$state"
        if [[ $active == 1 ]] && drm_enabled "$drm_dir"/card*-"$drm_connector"/enabled; then
          return 0
        fi
      fi
      sleep 0.2
    done
    printf '%s did not become active (Mutter and DRM) within %ss\n' "$gnome_dummy" "$enable_timeout" >&2
    gnome_stop >/dev/null 2>&1 || true
  fi
  if ((started_inhibitor)); then
    systemctl --user stop "$inhibit_unit.service" >/dev/null 2>&1 || true
  fi
  return 1
}

gnome_status() {
  local state active
  state=$("$gdctl" show | gnome_monitor "$gnome_dummy") || return
  read -r _ active _ <<<"$state"
  if [[ $active == 1 ]]; then printf 'streaming\n'; else printf 'normal\n'; fi
}

case "${1:-}" in
  wake|start|stop|status) ;;
  -h|--help) usage; exit 0 ;;
  *) usage >&2; exit 2 ;;
esac
if [[ $1 == stop ]]; then
  gaming_mode_off
fi
backend="${SUNSHINE_MODE_BACKEND:-}"
case "$backend" in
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
    fi ;;
  hypr) find_hypr_session || true ;;
  gnome)
    if [[ $1 == wake ]] && ! gnome_active wake; then
      exit 0
    fi ;;
  *) printf 'Invalid SUNSHINE_MODE_BACKEND: %s (expected hypr or gnome)\n' "$backend" >&2; exit 2 ;;
esac
if [[ $backend == gnome && $1 != wake ]]; then
  if [[ $1 == stop ]]; then
    systemctl --user stop "$inhibit_unit.service" >/dev/null 2>&1 || true
  fi
  gdctl="${GNOME_GDCTL:-$(command -v gdctl || printf '/run/current-system/sw/bin/gdctl')}"
  if ! command -v -- "$gdctl" >/dev/null 2>&1; then
    printf 'GNOME display control requires gdctl (or set GNOME_GDCTL)\n' >&2
    exit 1
  fi
fi
case "$backend:$1" in
  gnome:wake) gnome_wake wake ;;
  gnome:start)
    gnome_start
    gaming_mode_on ;;
  gnome:*) "gnome_$1" ;;
  hypr:wake) ;;
  hypr:start)
    start_streaming
    gaming_mode_on ;;
  hypr:stop) stop_streaming ;;
  hypr:status) status ;;
esac
