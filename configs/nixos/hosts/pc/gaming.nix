# Gaming configuration (Bluetooth, Xbox controllers, Steam)
{ lib, pkgs, ... }:

let
  activeMarker = "/run/gaming-mode.active";
  aiServices = [
    "llama-swap.service"
    "ollama.service"
  ];
  systemctl = "${pkgs.systemd}/bin/systemctl";

  gamingMode = pkgs.runCommand "gaming-mode" { } ''
    install -Dm755 ${./gaming-mode.py} "$out/bin/gaming-mode"
    # Isolate the sudo entry point from user site-packages and PYTHON* variables.
    sed -i '1c#!${lib.getExe pkgs.python3} -I' "$out/bin/gaming-mode"
    ${lib.getExe pkgs.python3} -I -c 'import ast, sys; ast.parse(open(sys.argv[1], "rb").read(), sys.argv[1])' "$out/bin/gaming-mode"
  '';

  sunshineCleanup = pkgs.writeShellScript "sunshine-cleanup" ''
    ${systemctl} --user stop sunshine-idle-inhibit.service || true
    stamp="''${XDG_RUNTIME_DIR:-/run/user/$UID}/sunshine-gaming-mode.active"
    # Match the active sudo rules if NixOS switched while Sunshine was running.
    gaming_mode=/run/current-system/sw/bin/gaming-mode
    if [[ ! -x $gaming_mode ]]; then
      gaming_mode=${gamingMode}/bin/gaming-mode
    fi
    if [[ -f $stamp ]] && "$gaming_mode" off; then
      ${pkgs.coreutils}/bin/rm -f -- "$stamp"
    fi
  '';
in
{
  # --- Bluetooth ---
  services.blueman.enable = true;

  hardware.bluetooth = {
    enable = true;
    powerOnBoot = true; # Automatically powers on Bluetooth after booting.
    settings.General = {
      experimental = true; # Show battery levels
      # Helps controllers reconnect more reliably.
      JustWorksRepairing = "always";
      FastConnectable = true;
    };
  };

  # --- Xbox Controller Support ---
  # Advanced driver for modern Xbox wireless controllers
  hardware.xpadneo.enable = true;
  # Disable ERTM to fix Bluetooth controller lag/disconnects
  boot.extraModprobeConfig = ''
    options bluetooth disable_ertm=Y
  '';

  # --- Steam ---
  programs.steam.enable = true;

  # --- GameMode ---
  # Gives games launched through `gamemoderun` higher CPU scheduling priority
  # and asks the system to switch into a performance-oriented profile while
  # the game is active.
  programs.gamemode = {
    enable = true;
    enableRenice = true;
    settings.general = {
      renice = 10;
      ioprio = 0;
      softrealtime = "auto";
      desiredgov = "performance";
      inhibit_screensaver = 1;
    };
  };

  # --- Sunshine (Game Streaming) ---
  # Note: Had to change per https://discourse.nixos.org/t/give-user-cap-sys-admin-p-capabillity/62611/2
  # In Sunshine Steam App use `sudo -u myuser setsid steam steam://open/bigpicture` as Detached Command.
  # In Steam Settings: Interface -> enable "GPU accelerated..." but disable "hardware video decoding".
  services.sunshine = {
    enable = true;
    autoStart = true;
    capSysAdmin = true;
    openFirewall = true;

    # The initial probe skips render-device bookkeeping, so the first client
    # launch re-probes before the prep hook can wake a blanked GNOME display.
    # Fail on source drift so this workaround gets reviewed on upgrades.
    package = pkgs.sunshine.overrideAttrs (old: {
      postPatch =
        (old.postPatch or "")
        + "\n"
        + ''
          probe_tail=$'      BOOST_LOG(debug) << "ENCODER STATUS ACTIVE_AV1_MODE: "sv << active_av1_mode;\n    }\n\n'
          substituteInPlace src/video.cpp --replace-fail \
            "$probe_tail    return 0;" \
            "$probe_tail"$'    (void) platf::needs_encoder_reenumeration();\n    return 0;'
        '';
    });
  };

  environment.systemPackages = [
    pkgs.mutter # gdctl for GNOME display switching.
    gamingMode
  ];

  # Keep NixOS switches and Comin from starting the AI services mid-game.
  systemd.services = lib.genAttrs (map (lib.removeSuffix ".service") aiServices) (_: {
    unitConfig.ConditionPathExists = "!${activeMarker}";
  });

  security.sudo.extraRules = lib.singleton {
    users = [ "basnijholt" ];
    runAs = "root";
    commands = lib.forEach [ "on" "off" ] (action: {
      command = "${gamingMode}/bin/gaming-mode ${action}";
      options = [ "NOPASSWD" ];
    });
  };

  systemd.user.services.sunshine.serviceConfig = {
    # Wake without unlocking GNOME; let wake failures trigger Sunshine's restart policy.
    ExecStartPre = "/home/basnijholt/.config/hypr/scripts/sunshine-mode.sh wake";
    ExecStopPost = "-${sunshineCleanup}";
  };
}
