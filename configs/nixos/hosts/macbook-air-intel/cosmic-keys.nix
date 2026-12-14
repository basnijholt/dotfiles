{
  lib,
  pkgs,
  ...
}:
let
  # The installed Air assigns uid 1000 at activation, not during evaluation.
  runtime = "/run/user/1000";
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
  # Same chords as macos-hotkey-app-switcher. Keep optional apps optional.
  apps = {
    "1" = [
      "1password"
      "1Password"
      "com.1password.1password"
    ];
    "3" = [
      "t3-code"
      "T3 Code"
      "com.t3tools.t3code"
    ];
    b = [
      "brave"
      "brave-browser"
      "com.brave.Browser"
    ];
    c = [
      "gnome-calendar"
      "org.gnome.Calendar"
    ];
    e = [
      "thunderbird"
      "org.mozilla.Thunderbird"
    ];
    g = [
      "google-chrome-stable"
      "google-chrome"
      "com.google.Chrome"
    ];
    m = [
      "mindroom-chat"
      "MindRoom Chat"
      "chat.mindroom.app"
    ];
    p = [
      "spotify"
      "com.spotify.Client"
    ];
    s = [
      "slack"
      "com.slack.Slack"
    ];
    t = [
      "ghostty"
      "com.mitchellh.ghostty"
    ];
    u = [
      "cursor"
      "Cursor"
    ];
    v = [
      "code"
      "code-url-handler"
      "com.visualstudio.code"
    ];
    x = [
      "codex-desktop"
      "Codex"
      "com.openai.codex"
    ];
    z = [
      "zoom"
      "zoom.us"
      "us.zoom.Zoom"
    ];
  };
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
  # An app-aware translation is needed for terminals. Never swap the physical
  # Control key: Ctrl+C still interrupts a shell; Command+C copies instead.
  keys = pkgs.writeText "air-command.yml" ''
    keymap:
      - name: Terminal clipboard
        exact_match: true
        application:
          only: [com.mitchellh.ghostty, com.system76.CosmicTerm, Alacritty, kitty, org.gnome.Terminal]
        remap:
          Super-c: Ctrl-Shift-c
          Super-v: Ctrl-Shift-v
          Super-z: Super-z
      - name: Mac editing
        exact_match: true
        remap:
          Super-c: Ctrl-c
          Super-v: Ctrl-v
          Super-z: Ctrl-z
          Super-Shift-z: Ctrl-Shift-z
          Super-x: Ctrl-x
          Super-a: Ctrl-a
          Super-s: Ctrl-s
          Super-f: Ctrl-f
          Super-w: Ctrl-w
          Super-t: Ctrl-t
          Super-l: Ctrl-l
          Ctrl-Alt-u: [Ctrl-Alt-Left, Ctrl-Alt-Up]
          Ctrl-Alt-i: [Ctrl-Alt-Right, Ctrl-Alt-Up]
          Ctrl-Alt-j: [Ctrl-Alt-Left, Ctrl-Alt-Down]
          Ctrl-Alt-k: [Ctrl-Alt-Right, Ctrl-Alt-Down]
  '';
in
{
  environment.systemPackages = [
    defaults
    app
    focus
    pkgs.xremap
    pkgs.gnome-calendar
  ];
  environment.etc."air-command.yml".source = keys;
  hardware.uinput.enable = true;
  # Limit input access to this service, never add the login account to input.
  systemd.paths.air-command = {
    wantedBy = [ "graphical.target" ];
    pathConfig.PathExistsGlob = "${runtime}/wayland-[0-9]";
  };
  systemd.services.air-command = {
    description = "Mac editing shortcuts for the COSMIC session";
    environment.XDG_RUNTIME_DIR = runtime;
    serviceConfig = {
      User = "basnijholt";
      SupplementaryGroups = [
        "input"
        "uinput"
      ];
      NoNewPrivileges = true;
      PrivateTmp = true;
      ProtectHome = "read-only";
      ProtectSystem = "strict";
      RestrictAddressFamilies = [
        "AF_UNIX"
        "AF_NETLINK"
      ];
      Restart = "on-failure";
      RestartSec = 3;
    };
    script = ''
      for socket in "$XDG_RUNTIME_DIR"/wayland-[0-9]; do
        test -S "$socket" || continue
        export WAYLAND_DISPLAY="''${socket##*/}"
        ${pkgs.xremap}/bin/xremap --desktop cosmic --no-window-logging --allow-launch false --watch=device ${keys} &
        pid=$!
        while test -S "$socket"; do kill -0 "$pid" 2>/dev/null || exit 1; sleep 2; done
        kill "$pid" 2>/dev/null || true
        wait "$pid" || true
        exit 0
      done
    '';
  };
}
