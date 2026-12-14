{
  config,
  lib,
  pkgs,
  ...
}:
let
  plasma = config.services.desktopManager.plasma6.enable;
  backend = if plasma then "kde" else "cosmic";
  terminals = [
    "com.mitchellh.ghostty"
    "Alacritty"
    "kitty"
  ]
  ++ (
    if plasma then
      [
        "ghostty"
        "org.kde.konsole"
        "konsole"
      ]
    else
      [
        "com.system76.CosmicTerm"
        "org.gnome.Terminal"
      ]
  );
  # The installed Air assigns uid 1000 at activation, not during evaluation.
  runtime = "/run/user/1000";
  # Translate Command without swapping physical Control: Ctrl+C still interrupts a shell.
  keys = (pkgs.formats.yaml { }).generate "air-command.yml" {
    keymap =
      lib.optional plasma {
        name = "KRunner";
        exact_match = true;
        remap.Super-space = "Alt-space";
      }
      ++ [
        {
          name = "Terminal clipboard";
          exact_match = true;
          application.only = terminals;
          remap = {
            Super-c = "Ctrl-Shift-c";
            Super-v = "Ctrl-Shift-v";
          }
          // lib.optionalAttrs (!plasma) { Super-z = "Super-z"; };
        }
        (
          {
            name = "Mac editing";
            exact_match = true;
            remap = {
              Super-c = "Ctrl-c";
              Super-v = "Ctrl-v";
              Super-z = "Ctrl-z";
              Super-Shift-z = "Ctrl-Shift-z";
              Super-x = "Ctrl-x";
              Super-a = "Ctrl-a";
              Super-s = "Ctrl-s";
              Super-f = "Ctrl-f";
              Super-w = "Ctrl-w";
              Super-t = "Ctrl-t";
              Super-l = "Ctrl-l";
            }
            // lib.optionalAttrs (!plasma) {
              # Plasma uses native KWin corner actions instead.
              Ctrl-Alt-u = [
                "Ctrl-Alt-Left"
                "Ctrl-Alt-Up"
              ];
              Ctrl-Alt-i = [
                "Ctrl-Alt-Right"
                "Ctrl-Alt-Up"
              ];
              Ctrl-Alt-j = [
                "Ctrl-Alt-Left"
                "Ctrl-Alt-Down"
              ];
              Ctrl-Alt-k = [
                "Ctrl-Alt-Right"
                "Ctrl-Alt-Down"
              ];
            };
          }
          // lib.optionalAttrs plasma { application.not = terminals; }
        )
      ];
  };
in
{
  imports = [ ../../optional/audio.nix ];
  # Comin switches to the base system, which would end the graphical session.
  services.comin.enable = lib.mkForce false;
  environment.systemPackages = with pkgs; [
    brave
    firefox-bin
    ghostty
    vscode
    thunderbird-bin
    brightnessctl
    gnome-calendar
    (callPackage ./mindroom-chat.nix { })
    xremap
    wl-clipboard
  ];

  environment.etc."air-command.yml".source = keys;
  hardware.uinput.enable = true;
  # Limit input access to this service, never add the login account to input.
  systemd.paths.air-command = {
    wantedBy = [ "graphical.target" ];
    pathConfig.PathExistsGlob = "${runtime}/wayland-[0-9]";
  };
  systemd.services.air-command = {
    description = "Mac editing shortcuts for the ${if plasma then "Plasma" else "COSMIC"} session";
    environment = {
      XDG_RUNTIME_DIR = runtime;
    }
    // lib.optionalAttrs plasma {
      # KWin loads xremap's scripts over D-Bus, outside the private /tmp.
      DBUS_SESSION_BUS_ADDRESS = "unix:path=${runtime}/bus";
      KDE_SESSION_VERSION = "6";
      TMPDIR = "/run/air-command";
    };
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
    }
    // lib.optionalAttrs plasma {
      RuntimeDirectory = "air-command";
      RuntimeDirectoryMode = "0700";
    };
    script = ''
      for socket in "$XDG_RUNTIME_DIR"/wayland-[0-9]; do
        test -S "$socket" || continue
        export WAYLAND_DISPLAY="''${socket##*/}"
        ${pkgs.xremap}/bin/xremap --desktop ${backend} --no-window-logging --allow-launch false --watch=device ${keys} &
        pid=$!
        while test -S "$socket"; do kill -0 "$pid" 2>/dev/null || exit 1; sleep 2; done
        kill "$pid" 2>/dev/null || true
        wait "$pid" || true
        exit 0
      done
    '';
  };
}
