#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
script="$script_dir/sunshine-mode.sh"

bash -n "$script"

if rg -Fq '"${real_output},disable"' "$script"; then
  printf 'sunshine-mode must never disable the real Hyprland desktop output\n' >&2
  exit 1
fi

test_dir=$(mktemp -d)
trap 'rm -rf "$test_dir"' EXIT
export TEST_DIR="$test_dir"
export PATH="$test_dir/bin:$PATH"
export XDG_RUNTIME_DIR="$test_dir/runtime"
unset DBUS_SESSION_BUS_ADDRESS XDG_CURRENT_DESKTOP HYPRLAND_INSTANCE_SIGNATURE
unset SUNSHINE_MODE_BACKEND SUNSHINE_DRM_CONNECTOR GNOME_GDCTL GNOME_DUMMY_MODE GNOME_DUMMY_DEFAULT_MODE
unset GNOME_REAL_OUTPUT GNOME_DUMMY_OUTPUT HYPR_REAL_OUTPUT HYPR_DUMMY_OUTPUT HYPR_DUMMY_RULE SUNSHINE_MODE_WORKSPACE
export SUNSHINE_DRM_SYSFS_DIR="$test_dir/drm"
export SUNSHINE_GNOME_STATE_FILE="$test_dir/gnome-state/real.state"
state_file="$SUNSHINE_GNOME_STATE_FILE"
export SUNSHINE_MODE_TIMEOUT=3
export SUNSHINE_CLIENT_WIDTH=1920 SUNSHINE_CLIENT_HEIGHT=1080 SUNSHINE_CLIENT_FPS=120
mkdir -p "$test_dir/bin" "$XDG_RUNTIME_DIR" "$SUNSHINE_DRM_SYSFS_DIR/card1-HDMI-A-1"
log="$test_dir/commands"

cat >"$test_dir/bin/stub" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
name=${0##*/}
state=${TEST_DIR:?}
printf '%s %s\n' "$name" "$*" >>"$state/commands"
case "$name:$1" in
  gdctl:show)
    printf 'Monitors:\n'
    if [[ ! -f $state/missing-dp ]]; then
      printf '├──Monitor DP-1 (Dell Inc. 40")\n'
      if [[ ${2:-} == -m ]]; then
        printf '│  └──Modes (1)\n│      └──1920x1080@120.000\n'
      elif [[ -f $state/inactive-dp ]]; then
        printf '│  └──Preferred mode\n│      └──2560x1440@60.000\n'
      else
        printf '│  └──Current mode\n│      └──5120x2160@120.000\n'
      fi
    fi
    cat <<'DISPLAY'
└──Monitor HDMI-1 (IDV 28")
   ├──Product: AOC28E850.HDR
DISPLAY
    if [[ ${2:-} == -m ]]; then
      cat <<'DISPLAY'
   └──Modes (5)
       ├──3840x2160@60.000
       ├──1920x1080@60.000
       ├──1920x1080@121.000
       ├──1920x1080@119.879
       └──1920x1200@120.000
DISPLAY
    fi
    printf '\nLogical monitors:\n'
    if [[ ! -f $state/missing-dp && ! -f $state/inactive-dp ]]; then
      cat <<'DISPLAY'
├──Logical monitor #1
│  ├──Scale: 1.6666666269302368
│  └──Monitors: (1)
│      └──DP-1 (Dell Inc. 40")
DISPLAY
    fi
    if [[ -f $state/gnome-streaming ]]; then
      cat <<'DISPLAY'
└──Logical monitor #2
   ├──Scale: 1.0
   └──Monitors: (1)
       └──HDMI-1 (IDV 28")
DISPLAY
    fi
    ;;
  gdctl:set)
    if [[ " $* " == *' -M HDMI-1 '* ]]; then
      touch "$state/gnome-streaming"
      if [[ " $* " != *' -M DP-1 '* ]]; then
        touch "$state/inactive-dp"
      fi
    else
      rm -f "$state/gnome-streaming" "$state/inactive-dp"
    fi
    ;;
  gdbus:call)
    case " $* " in
      *' org.freedesktop.DBus.NameHasOwner '*)
        if [[ -f $state/no-gnome ]]; then
          printf '(false,)\n'
        else
          printf '(true,)\n'
        fi
        ;;
      *' org.gnome.ScreenSaver.SetActive false '*)
        printf 'session %s %s\n' "$XDG_RUNTIME_DIR" "$DBUS_SESSION_BUS_ADDRESS" >>"$state/commands"
        ;;
      *' org.freedesktop.DBus.Properties.Set org.gnome.Mutter.DisplayConfig PowerSaveMode <int32 0> '*)
        rm -f "$state/waking"
        ;;
      *' org.freedesktop.DBus.Properties.Get org.gnome.Mutter.DisplayConfig PowerSaveMode '*)
        if [[ -f $state/waking ]]; then
          printf '(<0>,)\n'
        else
          touch "$state/waking"
          printf '(<3>,)\n'
        fi
        ;;
      *) exit 1 ;;
    esac
    ;;
  systemctl:--user)
    case "$2" in
      is-active) [[ -f $state/inhibitor ]] ;;
      stop) rm -f "$state/inhibitor" ;;
      *) exit 1 ;;
    esac
    ;;
  systemd-run:--user)
    printf 'transient service stdout must not reach Sunshine\n'
    printf 'transient service stderr must not reach Sunshine\n' >&2
    touch "$state/inhibitor"
    ;;
  hyprctl:monitors)
    [[ ${HYPRLAND_INSTANCE_SIGNATURE:-} == active-hypr ]] || exit 1
    printf '[{"name":"DP-1"},{"name":"HDMI-A-1"}]\n'
    ;;
  hyprctl:workspaces) printf '[{"monitor":"HDMI-A-1","id":10,"name":"10"}]\n' ;;
  hyprctl:dispatch|hyprctl:keyword) ;;
  *) exit 1 ;;
esac
STUB
chmod +x "$test_dir/bin/stub"
for name in gdctl gdbus systemd-run systemctl hyprctl; do
  ln -s stub "$test_dir/bin/$name"
done

check() {
  if ! "$@"; then
    printf 'Assertion failed: %s\nLogged commands:\n' "$*" >&2
    cat "$log" >&2
    exit 1
  fi
}

# The physical output alone doesn't imply streaming. Auto-detect GNOME by
# either the desktop name or the session bus, even with a stale Hypr signature.
check test "$(XDG_CURRENT_DESKTOP=ubuntu:GNOME bash "$script" status)" = normal
check test "$(HYPRLAND_INSTANCE_SIGNATURE=stale bash "$script" status)" = normal
check grep -Fq 'org.freedesktop.DBus.NameHasOwner org.gnome.Mutter.DisplayConfig' "$log"

power_set='org.freedesktop.DBus.Properties.Set org.gnome.Mutter.DisplayConfig PowerSaveMode <int32 0>'
power_get='org.freedesktop.DBus.Properties.Get org.gnome.Mutter.DisplayConfig PowerSaveMode'
unlock='org.gnome.ScreenSaver.SetActive false'
start_dummy='gdctl set -l logical -L -M HDMI-1 --mode 1920x1080@119.879 --scale 1 --primary'
restore_dp='gdctl set -l logical -L -M DP-1 --mode 5120x2160@120.000 --scale 1.6666666269302368 --primary'
saved_dp='5120x2160@120.000 1.6666666269302368'
stop_inhibitor='systemctl --user stop sunshine-idle-inhibit.service'

# The service hook must wake a real output even when the dummy is disabled,
# without touching the screen lock, layout, or inhibitor (or needing gdctl).
: >"$log"
mkdir "$SUNSHINE_DRM_SYSFS_DIR/card1-DP-1"
printf 'enabled\n' >"$SUNSHINE_DRM_SYSFS_DIR/card1-DP-1/enabled"
printf 'disabled\n' >"$SUNSHINE_DRM_SYSFS_DIR/card1-HDMI-A-1/enabled"
GNOME_GDCTL="$test_dir/missing-gdctl" check bash "$script" wake
check grep -Fq "$power_set" "$log"
check test "$(grep -Fc "$power_get" "$log")" = 2
check test "$(grep -Ec 'org\.gnome\.ScreenSaver|^(gdctl|systemctl|systemd-run) ' "$log")" = 0

# PowerSaveMode can reach zero before any DRM connector is enabled.
printf 'disabled\n' >"$SUNSHINE_DRM_SYSFS_DIR/card1-DP-1/enabled"
if bash "$script" wake 2>"$test_dir/warning"; then
  printf 'wake must wait for an enabled DRM connector when sysfs is available\n' >&2
  exit 1
fi
check grep -Fq 'GNOME displays did not wake' "$test_dir/warning"

# No compositor yet: ignore even a stale GNOME desktop name.
: >"$log"
touch "$test_dir/no-gnome"
XDG_CURRENT_DESKTOP=GNOME check bash "$script" wake
rm "$test_dir/no-gnome"
check test "$(grep -Fc "$power_set" "$log")" = 0

: >"$log"
printf 'enabled\n' >"$SUNSHINE_DRM_SYSFS_DIR/card1-HDMI-A-1/enabled"
# Exercise the override and session defaults as if launched by a user service.
XDG_RUNTIME_DIR='' SUNSHINE_MODE_BACKEND=gnome GNOME_GDCTL="$test_dir/bin/gdctl" \
  bash "$script" start >"$test_dir/start-output" 2>&1 || {
    cat "$test_dir/start-output" >&2
    exit 1
  }
check test ! -s "$test_dir/start-output"
check test "$(sed -n 's/^gdbus .* --method //p' "$log")" = \
  "$(printf '%s\n' "$power_set" "$unlock" "$power_get" "$power_get")"
check grep -Fxq "session /run/user/$UID unix:path=/run/user/$UID/bus" "$log"
check grep -Fxq 'systemd-run --user --unit=sunshine-idle-inhibit --collect gnome-session-inhibit --inhibit idle --reason Sunshine streaming sleep infinity' "$log"
check grep -Fxq "$start_dummy" "$log"
check cmp -s <(printf '%s\n' "$saved_dp") "$state_file"
check test "$(bash "$script" status)" = streaming

# While DP-1 is inactive, gdctl now reports only its preferred mode and no scale.
# Repeating start must not overwrite the original mode and fractional scale.
bash "$script" start
check test "$(grep -c '^systemd-run ' "$log")" = 1
check cmp -s <(printf '%s\n' "$saved_dp") "$state_file"
bash "$script" stop
check grep -Fxq "$stop_inhibitor" "$log"
check grep -Fxq "$restore_dp" "$log"
check test ! -e "$state_file"
check test "$(bash "$script" status)" = normal

# Mutter listing the dummy as active is not enough if its KMS connector is
# still disabled. Check the override and that timeout undoes both changes.
unset SUNSHINE_GNOME_STATE_FILE
state_file="$XDG_RUNTIME_DIR/sunshine-gnome-real.state"
: >"$log"
mkdir "$SUNSHINE_DRM_SYSFS_DIR/card1-HDMI-A-2"
printf 'disabled\n' >"$SUNSHINE_DRM_SYSFS_DIR/card1-HDMI-A-2/enabled"
if SUNSHINE_DRM_CONNECTOR=HDMI-A-2 SUNSHINE_MODE_TIMEOUT=1 bash "$script" start 2>"$test_dir/warning"; then
  printf 'start must wait for the configured DRM connector to become enabled\n' >&2
  exit 1
fi
check grep -Fq 'HDMI-1 did not become active' "$test_dir/warning"
check grep -Fxq "$start_dummy" "$log"
check grep -Fxq "$restore_dp" "$log"
check grep -Fxq "$stop_inhibitor" "$log"
check test ! -e "$test_dir/inhibitor"
check test ! -e "$state_file"
check test "$(bash "$script" status)" = normal

# If the snapshot cannot be written, leave the live desktop alone.
: >"$log"
mkdir "$test_dir/blocked-state"
if SUNSHINE_GNOME_STATE_FILE="$test_dir/blocked-state" bash "$script" start 2>"$test_dir/warning"; then
  printf 'start must not disable DP-1 without saving its state\n' >&2
  exit 1
fi
check grep -Fq 'Could not save GNOME display state' "$test_dir/warning"
check test "$(grep -c '^gdctl set ' "$log")" = 0
check test ! -e "$test_dir/inhibitor"

# Prefer the live settings when DP-1 is already active, even with saved state.
: >"$log"
printf '2560x1440@60.000 1\n' >"$state_file"
bash "$script" stop
check grep -Fxq "$restore_dp" "$log"
check test ! -e "$state_file"

# Reject invalid saved tokens and use the physical mode and default scale.
: >"$log"
touch "$test_dir/inactive-dp"
printf '5120x2160@120.000 0\n' >"$state_file"
bash "$script" stop
check grep -Fxq 'gdctl set -l logical -L -M DP-1 --mode 2560x1440@60.000 --scale 1 --primary' "$log"
check test ! -e "$state_file"

# In the absence of the real monitor, the dummy must be usable on its own.
rm "$SUNSHINE_DRM_SYSFS_DIR/card1-HDMI-A-1/enabled"
touch "$test_dir/missing-dp"
: >"$log"
SUNSHINE_CLIENT_FPS=144 bash "$script" start
check grep -Fxq 'gdctl set -l logical -L -M HDMI-1 --mode 3840x2160@60.000 --scale 1 --primary' "$log"
GNOME_DUMMY_MODE=1920x1080@60.000 bash "$script" start
check grep -Fxq 'gdctl set -l logical -L -M HDMI-1 --mode 1920x1080@60.000 --scale 1 --primary' "$log"
: >"$log"
bash "$script" stop 2>"$test_dir/warning"
check grep -Fq 'leaving HDMI-1 enabled' "$test_dir/warning"
check grep -Fxq "$stop_inhibitor" "$log"
check test "$(grep -c '^gdctl set ' "$log")" = 0
check test "$(bash "$script" status)" = streaming

# A responsive Hyprland instance takes precedence and keeps workspace handling.
: >"$log"
XDG_CURRENT_DESKTOP=GNOME HYPRLAND_INSTANCE_SIGNATURE=active-hypr check bash "$script" wake
check test "$(grep -c '^gdbus ' "$log")" = 0
XDG_CURRENT_DESKTOP=GNOME HYPRLAND_INSTANCE_SIGNATURE=active-hypr bash "$script" start
XDG_CURRENT_DESKTOP=GNOME HYPRLAND_INSTANCE_SIGNATURE=active-hypr bash "$script" stop
check grep -Fxq 'hyprctl keyword monitor HDMI-A-1,3840x2160@60,auto,1' "$log"
check grep -Fxq 'hyprctl dispatch workspace 10' "$log"
check grep -Fxq 'hyprctl dispatch moveworkspacetomonitor 10 DP-1' "$log"
check grep -Fxq 'hyprctl keyword monitor HDMI-A-1,disable' "$log"
check test "$(grep -c '^gdctl ' "$log")" = 0

printf 'sunshine-mode tests passed\n'
