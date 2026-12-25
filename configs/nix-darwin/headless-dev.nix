{ lib, ... }:
{
  imports = [ ./always-on.nix ];

  # nix-darwin runs this command through env after switching to the Brew user.
  # Bundle's cleanup setting does not suppress cleanup by child brew installs.
  options.homebrew.onActivation = lib.mkOption {
    type = lib.types.submodule {
      options.brewBundleCmd = lib.mkOption {
        apply = cmd: "HOMEBREW_NO_INSTALL_CLEANUP=1 ${cmd}";
      };
    };
  };

  config = {
    local.tamperLock.enable = true;

    homebrew = {
      enable = true;
      # Install missing formulae and casks only; don't update, upgrade, or remove existing installs.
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
  };
}
