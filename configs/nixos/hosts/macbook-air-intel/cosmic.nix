{
  lib,
  pkgs,
  ...
}:
let
  # Keep the known-good T2 kernel and drivers. Only COSMIC uses the newer
  # package set: this machine's original lock contains a pre-release desktop.
  stable = import (builtins.fetchTarball {
    url = "https://codeload.github.com/NixOS/nixpkgs/tar.gz/c555305170f8bdcc9d420912c04cdf3d6d61d08c";
    sha256 = "sha256-P2MPChVGraSc3Lt8RCUpTwu07reSinLxqmVV/rzq2io=";
  }) { system = "x86_64-linux"; };
in
{
  imports = [ ../../optional/audio.nix ];
  config = lib.mkMerge [
    (import ./cosmic-keys.nix {
      inherit
        lib
        pkgs
        stable
        ;
    })
    {
      system.nixos.tags = [ "cosmic" ];
      nixpkgs.overlays = [
        (_: _: {
          inherit (stable)
            cosmic-applets
            cosmic-bg
            cosmic-comp
            cosmic-edit
            cosmic-files
            cosmic-greeter
            cosmic-icons
            cosmic-idle
            cosmic-initial-setup
            cosmic-launcher
            cosmic-notifications
            cosmic-osd
            cosmic-panel
            cosmic-player
            cosmic-randr
            cosmic-screenshot
            cosmic-session
            cosmic-settings
            cosmic-settings-daemon
            cosmic-term
            cosmic-wallpapers
            cosmic-workspaces-epoch
            pop-launcher
            xdg-desktop-portal-cosmic
            ;
          cosmic-applibrary = stable.cosmic-app-library;
        })
      ];

      services.desktopManager.cosmic.enable = true;
      services.displayManager = {
        cosmic-greeter.enable = true;
        autoLogin.enable = lib.mkForce false;
        defaultSession = "cosmic";
      };
      environment.systemPackages = with pkgs; [
        stable.cosmic-osk
        stable.cosmic-sound-theme
        stable.cosmic-monitor
        brave
        firefox-bin
        ghostty
        vscode
        thunderbird-bin
        brightnessctl
        wl-clipboard
      ];
    }
  ];
}
