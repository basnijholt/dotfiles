#!/usr/bin/env bash
set -euo pipefail

script="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/sunshine-mode.sh"
test_dir=$(mktemp -d)
trap 'rm -rf "$test_dir"' EXIT
export TEST_DIR="$test_dir" PATH="$test_dir:$PATH" XDG_RUNTIME_DIR="$test_dir/run"
export SUNSHINE_DRM_SYSFS_DIR="$test_dir/drm" SUNSHINE_MODE_TIMEOUT=3
unset DBUS_SESSION_BUS_ADDRESS XDG_CURRENT_DESKTOP HYPRLAND_INSTANCE_SIGNATURE SUNSHINE_MODE_BACKEND
unset GNOME_GDCTL GNOME_REAL_OUTPUT GNOME_DUMMY_OUTPUT GNOME_DUMMY_MODE
unset SUNSHINE_GNOME_STATE_FILE SUNSHINE_DRM_CONNECTOR
unset HYPR_REAL_OUTPUT HYPR_DUMMY_OUTPUT HYPR_DUMMY_RULE SUNSHINE_MODE_WORKSPACE
mkdir -p "$XDG_RUNTIME_DIR" "$SUNSHINE_DRM_SYSFS_DIR/card1-HDMI-A-1"
connector="$SUNSHINE_DRM_SYSFS_DIR/card1-HDMI-A-1/enabled"
state="$XDG_RUNTIME_DIR/sunshine-gnome-real.state"
log="$test_dir/commands"

cat >"$test_dir/stub" <<'STUB'
#!/usr/bin/env bash
cd -- "$TEST_DIR" || exit 1
name=${0##*/}
printf '%s %s\n' "$name" "$*" >>commands
case "$name:$1" in
  gdbus:call)
    case " $* " in
      *NameHasOwner*) if [[ -f no-gnome ]]; then printf '(false,)\n'; else printf '(true,)\n'; fi ;;
      *Properties.Get*) printf '(<0>,)\n' ;;
      *Properties.Set*|*ScreenSaver.SetActive*) ;;
      *) exit 1 ;;
    esac ;;
  gdctl:show)
    if [[ -f streaming ]]; then
      mode=2560x1440@60.000 scale=1 output=HDMI-1
    else
      mode=5120x2160@120.000 scale=1.6666666269302368 output=DP-1
    fi
    printf 'Monitors:\n├──Monitor DP-1\n│  └──%s\n└──Monitor HDMI-1\n\nLogical monitors:\n└──Logical monitor #1\n   ├──Scale: %s\n   └──Monitors: (1)\n       └──%s\n' \
      "$mode" "$scale" "$output" ;;
  gdctl:set) if [[ " $* " == *' -M HDMI-1 '* ]]; then touch streaming; else rm -f streaming; fi ;;
  systemd-run:--user)
    printf 'transient service stdout\n'; printf 'transient service stderr\n' >&2
    touch inhibitor ;;
  systemctl:--user)
    case "$2" in is-active) [[ -e inhibitor ]] ;; stop) rm -f inhibitor ;; *) exit 1 ;; esac ;;
  hyprctl:monitors)
    [[ ${HYPRLAND_INSTANCE_SIGNATURE:-} == test-hypr ]] || exit 1
    printf '[{"name":"DP-1"},{"name":"HDMI-A-1"}]\n' ;;
  hyprctl:workspaces) printf '[{"monitor":"HDMI-A-1","id":10,"name":"10"}]\n' ;;
  hyprctl:keyword|hyprctl:dispatch) ;;
  *) exit 1 ;;
esac
STUB
chmod +x "$test_dir/stub"
for name in gdctl gdbus systemctl systemd-run hyprctl; do ln -s stub "$test_dir/$name"; done
run() { bash "$script" "$@"; }
check() { "$@" || { printf 'Assertion failed: %s\n' "$*" >&2; cat "$log" >&2; exit 1; }; }

# A stale desktop name does not make wake contact a nonexistent compositor.
power_set='Properties.Set org.gnome.Mutter.DisplayConfig PowerSaveMode <int32 0>'
touch "$test_dir/no-gnome"
XDG_CURRENT_DESKTOP=GNOME check run wake
check test "$(grep -Fc "$power_set" "$log")" = 0
rm "$test_dir/no-gnome"
printf 'enabled\n' >"$connector"
run wake
check grep -Fq "$power_set" "$log"
check grep -Fq 'Properties.Get org.gnome.Mutter.DisplayConfig PowerSaveMode' "$log"
check test "$(grep -Ec 'ScreenSaver.SetActive|^gdctl ' "$log")" = 0

# Only the dummy is active during a stream; the physical DP-1 mode now reported
# by Mutter differs from the original mode and no longer has a logical scale.
start_dummy='gdctl set -l logical -L -M HDMI-1 --mode 3840x2160@60.000 --scale 1 --primary'
restore_dp='gdctl set -l logical -L -M DP-1 --mode 5120x2160@120.000 --scale 1.6666666269302368 --primary'
saved_dp='5120x2160@120.000 1.6666666269302368'
run start >"$test_dir/start-output" 2>&1
check test ! -s "$test_dir/start-output"
check grep -Fxq "$start_dummy" "$log"
check cmp -s <(printf '%s\n' "$saved_dp") "$state"
check grep -Fq 'org.gnome.ScreenSaver.SetActive false' "$log"
check grep -Fxq 'systemd-run --user --unit=sunshine-idle-inhibit --collect gnome-session-inhibit --inhibit idle --reason Sunshine streaming sleep infinity' "$log"
check test "$(run status)" = streaming
run start
check cmp -s <(printf '%s\n' "$saved_dp") "$state"
check test "$(grep -c '^systemd-run ' "$log")" = 1
run stop
check grep -Fxq "$restore_dp" "$log"
check test "$(run status)" = normal
check test ! -e "$state"
check test ! -e "$test_dir/inhibitor"

# A logical dummy without DRM readiness must time out and roll back.
: >"$log"
printf 'disabled\n' >"$connector"
if SUNSHINE_MODE_TIMEOUT=1 run start 2>"$test_dir/error"; then
  printf 'start must fail when the DRM connector stays disabled\n' >&2
  exit 1
fi
check grep -Fq 'did not become active' "$test_dir/error"
check grep -Fxq "$start_dummy" "$log"
check grep -Fxq "$restore_dp" "$log"
check test ! -e "$state"
check test ! -e "$test_dir/inhibitor"

# Hyprland takes precedence over GNOME and still manages the stream workspace.
: >"$log"
export HYPRLAND_INSTANCE_SIGNATURE=test-hypr
run start
run stop
check grep -Fxq 'hyprctl keyword monitor HDMI-A-1,3840x2160@60,auto,1' "$log"
check grep -Fxq 'hyprctl dispatch workspace 10' "$log"
check grep -Fxq 'hyprctl dispatch moveworkspacetomonitor 10 DP-1' "$log"
check grep -Fxq 'hyprctl keyword monitor HDMI-A-1,disable' "$log"
check test "$(grep -Ec '^(gdctl|gdbus) ' "$log")" = 0
printf 'sunshine-mode tests passed\n'
