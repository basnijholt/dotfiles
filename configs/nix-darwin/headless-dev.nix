{
  imports = [ ./always-on.nix ];

  local.tamperLock.enable = true;

  homebrew = {
    enable = true;
    # Install missing casks only; don't update, upgrade, or remove existing installs.
    onActivation = {
      autoUpdate = false;
      cleanup = "none";
      upgrade = false;
    };
    casks = [
      "1password"
      "brave-browser"
      "google-chrome"
      "iterm2"
      "tailscale-app"
    ];
  };
}
