{ lib, ... }:
{
  imports = [ ./always-on.nix ];

  local.tamperLock.physicalIdle = true;
  system.activationScripts.power.text = lib.mkAfter "pmset -b sleep 1\n";
  services.macos-hotkey-app-switcher.enable = true;

  homebrew.casks = [
    "1password"
    "brave-browser"
    "google-chrome"
    "iterm2"
    "tailscale-app"
  ];
}
