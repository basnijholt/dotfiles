{ lib, pkgs, ... }:
let
  apps = import ./air-apps.nix;
  script = pkgs.runCommand "air-kwin-shortcuts" { } ''
    dir=$out/share/kwin/scripts/airkeys
    mkdir -p "$dir/contents/code"
    cat > "$dir/metadata.json" <<'JSON'
    {
      "KPackageStructure": "KWin/Script",
      "KPlugin": {"Name": "Air shortcuts", "Id": "airkeys", "EnabledByDefault": true},
      "X-Plasma-API": "javascript"
    }
    JSON
    echo ${lib.escapeShellArg "const apps = ${builtins.toJSON apps};"} > "$dir/contents/code/main.js"
    cat ${./plasma-keys.js} >> "$dir/contents/code/main.js"
  '';
  launcher = pkgs.writeShellScript "air-app" ''
    case "''${1%%-*}" in
      ${lib.concatStringsSep "\n" (
        lib.mapAttrsToList (key: ids: "${key}) cmd=${lib.escapeShellArg (builtins.head ids)} ;;") apps
      )}
      *) exit 2 ;;
    esac
    if command -v "$cmd" >/dev/null; then exec "$cmd"; fi
    exec ${pkgs.libnotify}/bin/notify-send 'App shortcut' "$cmd is not installed on this MacBook."
  '';
in
{
  imports = [ ./desktop.nix ];
  system.nixos.tags = [ "plasma" ];
  services.desktopManager.plasma6.enable = true;
  services.displayManager = {
    sddm.enable = true;
    sddm.wayland.enable = true;
    autoLogin.enable = lib.mkForce false;
    defaultSession = "plasma";
  };

  # PowerDevil handles the lid and idle itself, independently of logind.
  # T2 input can die after suspend. Lock instead, without disabling blanking.
  environment.etc."xdg/powerdevilrc".text =
    lib.concatMapStrings
      (profile: ''
        [${profile}][SuspendAndShutdown]
        AutoSuspendAction[$i]=0
        LidAction[$i]=32
      '')
      [
        "AC"
        "Battery"
        "LowBattery"
      ];

  environment.systemPackages = [
    script
    pkgs.kdePackages.kate
    pkgs.kdePackages.konsole
  ];
  systemd.user.services."air-app@" = {
    description = "Launch an Air shortcut from KWin";
    # Inherit the session PATH, including NixOS wrappers and Home Manager tools.
    enableDefaultPath = false;
    partOf = [ "graphical-session.target" ];
    unitConfig.CollectMode = "inactive-or-failed";
    serviceConfig = {
      ExecStart = "${launcher} %i";
      ExitType = "cgroup";
    };
  };
}
