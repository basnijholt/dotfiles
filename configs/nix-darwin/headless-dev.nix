{
  imports = [ ./always-on.nix ];

  local.tamperLock.enable = true;

  homebrew.casks = [
    "1password"
    "brave-browser"
    "google-chrome"
    "iterm2"
    "tailscale-app"
  ];
}
