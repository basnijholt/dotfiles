{ lib, ... }:
{
  imports = [
    ./iso.nix
    ../hosts/macbook-air-intel/apple-t2.nix
  ];

  nixpkgs.config.allowUnfree = true; # Apple firmware
  networking.wireless.enable = lib.mkForce false; # Use NetworkManager instead.
  networking.networkmanager.plugins = lib.mkForce [ ];

  # Keep iso.nix's console password instead of the minimal ISO's empty hash.
  users.users.root.initialHashedPassword = lib.mkForce null;
}
