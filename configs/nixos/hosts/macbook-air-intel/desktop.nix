{ lib, pkgs, ... }:

{
  imports = [
    ../../optional/desktop.nix
    ../../optional/audio.nix
  ];

  system.nixos.tags = [ "desktop" ];
  services.desktopManager.gnome.enable = lib.mkForce false;
  services.displayManager = {
    autoLogin.enable = lib.mkForce false;
    defaultSession = "hyprland-uwsm";
  };

  # Use the laptop config only in this session. Dotbot owns ~/.config/hypr,
  # whose PC config targets a different Hyprland version and external displays.
  programs.uwsm.waylandCompositors.hyprland.extraArgs = [
    "--config"
    "/etc/hypr/air.conf"
  ];
  environment.etc."hypr/air.conf".source = ./air.conf;
  environment.etc."xdg/waybar/air.json".text = builtins.toJSON {
    layer = "top";
    modules-left = [ "hyprland/workspaces" ];
    modules-center = [ "clock" ];
    modules-right = [ "tray" "pulseaudio" "network" "battery" ];
    spacing = 14;
    network.format-wifi = "{essid} {signalStrength}%";
    network.format-ethernet = "LAN";
    battery.format = "{capacity}%";
    pulseaudio.format = "Vol {volume}%";
  };
  security.polkit.enable = true;
  programs.hyprlock.enable = true;
  programs.nm-applet.enable = true;
  services.gvfs.enable = true;
  services.udisks2.enable = true;
  environment.systemPackages = with pkgs; [
    brave
    firefox-bin
    ghostty
    nautilus
    vscode
    waybar
    mako
    wl-clipboard
    cliphist
    hyprshot
    pavucontrol
    playerctl
    brightnessctl
    rofi
  ];
  systemd.user.services.air-polkit = {
    description = "Graphical authentication for Hyprland";
    wantedBy = [ "graphical-session.target" ];
    partOf = [ "graphical-session.target" ];
    serviceConfig.ExecStart = "${pkgs.polkit_gnome}/libexec/polkit-gnome-authentication-agent-1";
  };
}
