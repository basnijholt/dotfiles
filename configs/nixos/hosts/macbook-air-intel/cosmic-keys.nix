{
  lib,
  pkgs,
  ...
}:
let
  focus =
    pkgs.runCommandCC "air-focus"
      {
        nativeBuildInputs = [
          pkgs.wayland-scanner
          pkgs.pkg-config
        ];
        buildInputs = [ pkgs.wayland ];
      }
      ''
        protocols=${pkgs.cosmic-protocols.src}/unstable
        wayland-scanner client-header "$protocols/cosmic-toplevel-info-unstable-v1.xml" info.h
        wayland-scanner client-header "$protocols/cosmic-toplevel-management-unstable-v1.xml" manager.h
        for xml in "$protocols"/cosmic-{toplevel-info,toplevel-management,workspace}-unstable-v1.xml \
            ${pkgs.wayland-protocols}/share/wayland-protocols/staging/ext-{foreign-toplevel-list,workspace}/*.xml; do
          wayland-scanner private-code "$xml" "$(basename "$xml").c"
        done
        mkdir -p "$out/bin"
        $CC -std=c11 -Wall -Werror -I. ${./cosmic-focus.c} *.c $(pkg-config --cflags --libs wayland-client) -o "$out/bin/air-focus"
      '';
  apps = import ./air-apps.nix;
  app = pkgs.writeShellScriptBin "air-app" ''
    case "$1" in
      ${lib.concatStringsSep "\n" (
        lib.mapAttrsToList (key: ids: "${key}) set -- ${lib.escapeShellArgs ids} ;;") apps
      )}
      *) exit 2 ;;
    esac
    if ${focus}/bin/air-focus "$@"; then exit 0; fi
    if command -v "$1" >/dev/null; then exec "$1"; fi
    exec ${pkgs.libnotify}/bin/notify-send 'App shortcut' "$1 is not installed on this MacBook."
  '';
  defaults = pkgs.runCommand "air-cosmic-defaults" { } ''
    root=$out/share/cosmic
    mkdir -p "$root/com.system76.CosmicComp/v1" "$root/com.system76.CosmicSettings.Shortcuts/v1"
    echo false > "$root/com.system76.CosmicComp/v1/autotile"
    # COSMIC has its own suspend timers, independent of logind.
    idle=$root/com.system76.CosmicIdle/v1
    mkdir -p "$idle"
    echo None > "$idle/suspend_on_battery_time"
    echo None > "$idle/suspend_on_ac_time"
    cat > "$root/com.system76.CosmicSettings.Shortcuts/v1/custom" <<'RON'
    {
      (modifiers: [Super], key: "space"): System(Launcher),
      (modifiers: [Super], key: "Tab"): System(WindowSwitcher),
      (modifiers: [Super, Shift], key: "Tab"): System(WindowSwitcherPrevious),
      (modifiers: [Super], key: "Return"): Spawn("ghostty"),
      (modifiers: [Ctrl, Alt], key: "Left"): Move(Left),
      (modifiers: [Ctrl, Alt], key: "Right"): Move(Right),
      (modifiers: [Ctrl, Alt], key: "Up"): Move(Up),
      (modifiers: [Ctrl, Alt], key: "Down"): Move(Down),
      (modifiers: [Ctrl, Alt], key: "Return"): Maximize,
      ${lib.concatMapStringsSep "\n" (
        k: ''(modifiers: [Ctrl, Alt, Shift], key: "${k}"): Spawn("air-app ${k}"),''
      ) (builtins.attrNames apps)}
    }
    RON
  '';
in
{
  environment.systemPackages = [
    defaults
    app
    focus
  ];
}
