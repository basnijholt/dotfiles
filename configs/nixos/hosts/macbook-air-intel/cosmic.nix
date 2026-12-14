{ lib, pkgs, ... }:
{
  imports = [
    ../../optional/audio.nix
    ./cosmic-keys.nix
  ];

  # Comin switches to the base system, which would end the graphical session.
  services.comin.enable = lib.mkForce false;

  system.nixos.tags = [ "cosmic" ];
  services.desktopManager.cosmic.enable = true;
  services.displayManager = {
    cosmic-greeter.enable = true;
    autoLogin.enable = lib.mkForce false;
    defaultSession = "cosmic";
  };
  environment.systemPackages = with pkgs; [
    brave
    firefox-bin
    ghostty
    vscode
    thunderbird-bin
    brightnessctl
    wl-clipboard
  ];
}
