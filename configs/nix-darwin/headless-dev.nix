{
  imports = [ ./always-on.nix ];

  local.tamperLock.physicalIdle = true;
  local.screensaverIdleTime = 0;
  services.macos-hotkey-app-switcher.enable = true;

  homebrew.casks = [
    "1password"
    "brave-browser"
    "google-chrome"
    "iterm2"
    "tailscale-app"
  ];
}
