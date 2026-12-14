{ lib, ... }:
{
  imports = [
    ./desktop.nix
    ./cosmic-keys.nix
  ];

  system.nixos.tags = [ "cosmic" ];
  services.desktopManager.cosmic.enable = true;
  services.displayManager = {
    cosmic-greeter.enable = true;
    autoLogin.enable = lib.mkForce false;
    defaultSession = "cosmic";
  };
}
