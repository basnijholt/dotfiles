# Gaming configuration (Bluetooth, Xbox controllers, Steam)
{ lib, pkgs, ... }:

let
  gamingGpuIndex = 0;
  gamingGpuPowerLimitW = 350; # RTX 3090 reference TDP; nvidia-undervolt.nix owns the normal limit.
  activeMarker = "/run/gaming-mode.active";
  aiServices = [
    "llama-swap.service"
    "ollama.service"
  ];
  systemctl = "${pkgs.systemd}/bin/systemctl";
  nvidiaSmi = "/run/current-system/sw/bin/nvidia-smi";
  cpufreq = "/sys/devices/system/cpu/cpu*/cpufreq";
  governors = "${cpufreq}/scaling_governor";
  eppFiles = "${cpufreq}/energy_performance_preference";

  gamingModeRoot = pkgs.writeShellScript "gaming-mode-root" ''
    set -euo pipefail
    shopt -s nullglob

    if (( $# != 1 )) || [[ $1 != on && $1 != off ]]; then
      printf 'Usage: gaming-mode-root on|off\n' >&2
      exit 2
    fi
    rc=0 governor=powersave
    if [[ $1 == on ]]; then
      : >${activeMarker}
      ${systemctl} stop ${lib.escapeShellArgs aiServices}
      if [[ -x ${nvidiaSmi} ]] && ${nvidiaSmi} --query-gpu=name --format=csv,noheader >/dev/null 2>&1; then
        ${nvidiaSmi} -i ${toString gamingGpuIndex} --power-limit=${toString gamingGpuPowerLimitW} >/dev/null
      fi
      governor=performance
    fi
    for path in ${governors}; do
      [[ ! -w $path ]] || printf '%s\n' "$governor" >"$path" || rc=1
    done
    if [[ $1 == off ]]; then
      # amd-pstate-epp rejects EPP writes until the governor is powersave.
      for path in ${eppFiles}; do
        [[ ! -w $path ]] || printf '%s\n' balance_performance >"$path" || rc=1
      done
      ${systemctl} try-restart power-profiles-daemon.service || rc=1
      ${systemctl} restart nv-power-limit.service || rc=1
      ${pkgs.coreutils}/bin/rm -f -- ${activeMarker} || rc=1
      ${systemctl} start ${lib.escapeShellArgs aiServices} || rc=1
    fi
    exit "$rc"
  '';

  gamingMode = pkgs.writeShellScriptBin "gaming-mode" ''
    set -euo pipefail
    shopt -s nullglob

    usage() { printf 'Usage: gaming-mode on|off|status\n'; }
    (( $# == 1 )) || { usage >&2; exit 2; }
    case "$1" in
      on|off)
        if (( EUID == 0 )); then exec ${gamingModeRoot} "$1"; fi
        exec /run/wrappers/bin/sudo -n ${gamingModeRoot} "$1" ;;
      status)
        states=()
        for service in ${lib.escapeShellArgs aiServices}; do
          state=$(${systemctl} is-active "$service" 2>/dev/null) || true
          states+=("$state")
          printf '%s: %s\n' "$service" "''${state:-unavailable}"
        done
        power=$(LC_ALL=C ${nvidiaSmi} -i ${toString gamingGpuIndex} --query-gpu=power.limit --format=csv,noheader 2>/dev/null) || power=
        power_band=$(${pkgs.gawk}/bin/awk -v limit=${toString gamingGpuPowerLimitW} \
          '$1 ~ /^[0-9]+([.][0-9]+)?$/ { print ($1 >= limit ? "high" : "normal") }' <<<"$power")
        [[ -n $power_band ]] || power=unavailable
        # /dev/null keeps sort off stdin when no cpufreq files exist.
        unique_values() {
          ${pkgs.coreutils}/bin/sort -u /dev/null "$@" 2>/dev/null | ${pkgs.coreutils}/bin/paste -sd ','
        }
        governor=$(unique_values ${governors}) || governor=
        epp=$(unique_values ${eppFiles}) || epp=
        mode=mixed
        case "''${states[*]}:$governor:$power_band" in
          'inactive inactive:performance:high')
            if [[ -z $epp || $epp == performance ]]; then mode=on; fi ;;
          'active active:powersave:normal')
            if [[ ,$epp, != *,performance,* ]]; then mode=off; fi ;;
        esac
        printf 'GPU ${toString gamingGpuIndex} power limit: %s\nCPU governor: %s\nCPU EPP: %s\ngaming-mode: %s\n' \
          "$power" "''${governor:-unavailable}" "''${epp:-unavailable}" "$mode" ;;
      -h|--help) usage ;;
      *) usage >&2; exit 2 ;;
    esac
  '';

  sunshineCleanup = pkgs.writeShellScript "sunshine-cleanup" ''
    ${systemctl} --user stop sunshine-idle-inhibit.service || true
    stamp="''${XDG_RUNTIME_DIR:-/run/user/$UID}/sunshine-gaming-mode.active"
    if [[ -f $stamp ]] && ${gamingMode}/bin/gaming-mode off; then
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
  systemd.services.llama-swap.unitConfig.ConditionPathExists = "!${activeMarker}";
  systemd.services.ollama.unitConfig.ConditionPathExists = "!${activeMarker}";

  security.sudo.extraRules = lib.singleton {
    users = [ "basnijholt" ];
    runAs = "root";
    commands = lib.forEach [ "on" "off" ] (action: {
      command = "${gamingModeRoot} ${action}";
      options = [ "NOPASSWD" ];
    });
  };

  systemd.user.services.sunshine.serviceConfig = {
    # Wake without unlocking GNOME; let wake failures trigger Sunshine's restart policy.
    ExecStartPre = "/home/basnijholt/.config/hypr/scripts/sunshine-mode.sh wake";
    ExecStopPost = "-${sunshineCleanup}";
  };
}
