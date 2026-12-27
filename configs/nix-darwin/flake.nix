# flake.nix
{
  description = "Darwin configuration";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    # Keep the daily guard on the Python executable approved for Input Monitoring.
    nixpkgs-physical-idle-python.url = "github:NixOS/nixpkgs/5845f98838c97f955775009bea141c8e442b692c";
    nix-darwin.url = "github:LnL7/nix-darwin";
    nix-darwin.inputs.nixpkgs.follows = "nixpkgs";
    comin.url = "github:nlewo/comin/v0.15.0";
    comin.inputs.nixpkgs.follows = "nixpkgs";
    # The M2's Nix 2.25 needs an explicit URL to avoid a registry lookup.
    comin.inputs.treefmt-nix.url = "github:numtide/treefmt-nix";
    comin.inputs.treefmt-nix.inputs.nixpkgs.follows = "nixpkgs";
    macos-hotkey-app-switcher.url = "github:basnijholt/macos-hotkey-app-switcher";
    macos-hotkey-app-switcher.inputs.nixpkgs.follows = "nixpkgs";
  };

  outputs =
    inputs@{
      self,
      nix-darwin,
      nixpkgs,
      nixpkgs-physical-idle-python,
      comin,
      macos-hotkey-app-switcher,
    }:
    let
      cominModule = import ./comin.nix { inherit comin; };
      mkDarwin =
        {
          privacyApps,
          primaryUser,
          extraModules ? [ ],
          virtualDisplayEligible ? false,
        }:
        nix-darwin.lib.darwinSystem {
          modules = [
            ./configuration.nix
            cominModule
            ./worktree-venv-cleanup.nix
            macos-hotkey-app-switcher.darwinModules.default
            ./charge-limit.nix
            ./tamper-lock.nix
            (import ./virtual-display.nix { eligible = virtualDisplayEligible; })
            {
              options = {
                privacyApps = nixpkgs.lib.mkOption {
                  type = nixpkgs.lib.types.bool;
                  default = false;
                };
              };
              config.privacyApps = privacyApps;
              config.system.primaryUser = primaryUser;
            }
          ]
          ++ extraModules;
        };
      m5Common = [
        ./homebrew.nix
        ./ollama.nix
        {
          networking.hostName = "basnijholt-macbook-pro-m5";
          networking.computerName = "basnijholt-macbook-pro-m5";
          homebrew.casks = [
            "betterdisplay"
            "stats"
          ];
          homebrew.extraConfig = ''
            cask "basnijholt/tap/back-to-bug", trusted: true # Rolling screen recorder
          '';
          services.macos-hotkey-app-switcher.enable = true;
        }
      ];
    in
    {
      darwinConfigurations = {
        # M5 Pro
        "basnijholt-macbook-pro-m5" = mkDarwin {
          privacyApps = true;
          primaryUser = "basnijholt";
          extraModules = m5Common ++ [
            {
              local.tamperLock.physicalIdleSeconds = 600;
              local.tamperLock.physicalIdlePython = nixpkgs-physical-idle-python.legacyPackages.aarch64-darwin.python3;
              # Undo persistent away-mode settings without zapping BetterDisplay.
              power.sleep.display = 10;
              power.restartAfterFreeze = false;
              system.activationScripts.power.text = nixpkgs.lib.mkAfter "pmset -a disablesleep 0\n";
              system.defaults.CustomUserPreferences."io.tailscale.ipn.macsys"."AlwaysOn.Enabled" = false;
            }
          ];
        };
        # Enter: sudo darwin-rebuild switch --flake ~/dotfiles/configs/nix-darwin#basnijholt-macbook-pro-m5-headless
        # Return: nixswitch (LocalHostName stays basnijholt-macbook-pro-m5).
        "basnijholt-macbook-pro-m5-headless" = mkDarwin {
          privacyApps = true;
          primaryUser = "basnijholt";
          virtualDisplayEligible = true;
          extraModules = m5Common ++ [
            ./always-on.nix
            {
              services.comin.hostname = "basnijholt-macbook-pro-m5-headless";
              local.tamperLock.enable = true;
              # Don't leave this portable Mac capped at 80% after returning to laptop mode.
              local.chargeLimit = nixpkgs.lib.mkForce null;
            }
          ];
        };
        # M5 Max
        "basnijholt-macbook-pro-m5-2" = mkDarwin {
          privacyApps = false;
          primaryUser = "basnijholt";
          extraModules = [
            ./homebrew.nix
            ./always-on.nix
            {
              networking.hostName = "basnijholt-macbook-pro-m5-2";
              networking.computerName = "basnijholt-macbook-pro-m5-2";
              # Unlike the M2, turn the display off after 10 min idle so the screen
              # locks. The Mac itself stays awake and reachable over SSH. Wake the
              # display with `caffeinate -u -t 1` before taking a screenshot over SSH.
              power.sleep.display = nixpkgs.lib.mkForce 10;
              homebrew.casks = [ "betterdisplay" ];
              services.macos-hotkey-app-switcher.enable = true;
            }
          ];
        };
        # M2 Pro that stays on with its lid closed, used remotely
        "basnijholt-macbook-pro-m2" = mkDarwin {
          privacyApps = true;
          primaryUser = "basnijholt";
          virtualDisplayEligible = true;
          extraModules = [
            ./headless-dev.nix
            ./imessage.nix
            {
              # Pinned so a name collision on the LAN can't turn it into "-3",
              # which breaks darwin-rebuild's LocalHostName flake lookup
              networking.hostName = "basnijholt-macbook-pro-m2";
              networking.computerName = "basnijholt-macbook-pro-m2";
              services.macos-hotkey-app-switcher.enable = true;
              homebrew = {
                casks = [ "betterdisplay" ];
                taps = [ "mindroom-ai/tap" ];
                extraConfig = ''
                  cask "mindroom-ai/tap/mindroom-chat", trusted: true
                '';
              };
            }
          ];
        };
        # Headless M1 Air; the shared charge limit skips unsupported macOS versions.
        "basnijholt-macbook-air-m1" = mkDarwin {
          privacyApps = false;
          primaryUser = "basnijholt";
          virtualDisplayEligible = true;
          extraModules = [
            # The login agent opens the existing, manually managed
            # ~/Applications/BetterDisplay.app; do not install the cask.
            ./headless-dev.nix
            {
              # Keep the LocalHostName stable for darwin-rebuild's flake lookup.
              networking.hostName = "basnijholt-macbook-air-m1";
              networking.computerName = "basnijholt-macbook-air-m1";
            }
          ];
        };
        # Marcella's M5 MacBook Air
        "marcellas-macbook-air" = mkDarwin {
          privacyApps = true;
          primaryUser = "marcellaholm";
          extraModules = [
            ./homebrew.nix
            {
              networking.hostName = "marcellas-macbook-air";
              networking.computerName = "Marcella’s MacBook Air";
              local.skipCasks = [ "inkscape" ];
              homebrew.taps = [ "mindroom-ai/tap" ];
              homebrew.extraConfig = ''
                cask "mindroom-ai/tap/mindroom-chat", trusted: true
              '';
              # Apps from her old MacBook Air that the shared list lacks
              homebrew.casks = [
                "adobe-acrobat-reader"
                "calibre"
                "chatgpt"
                "keyboard-maestro"
                "microsoft-edge"
                "notion"
                "onedrive"
                "stats"
                "sublime-text"
                "the-unarchiver"
                "void"
                "webtorrent"
                "whatsapp"
              ];
            }
            ({ config, lib, pkgs, ... }: {
              system.build.swerty = pkgs.runCommand "swerty-layout" { nativeBuildInputs = [ pkgs.unzip ]; } ''
                mkdir -p "$out"
                unzip ${pkgs.fetchurl {
                  url = "https://johanegustafsson.net/projects/swerty/swerty-mac.zip";
                  hash = "sha256-UQ/TnxWR3saFZRRsffnGN8Uvya1zozal68TbJSsoonY=";
                }} Swerty.keylayout Swerty.icns -d "$out"
              '';

              system.activationScripts.postActivation.text = lib.mkAfter ''
                /usr/bin/sudo -H -u ${lib.escapeShellArg config.system.primaryUser} -- /bin/sh -c '
                  layouts="$HOME/Library/Keyboard Layouts"
                  /bin/mkdir -p "$layouts" &&
                    /usr/bin/install -m 0644 "$1/Swerty.keylayout" "$1/Swerty.icns" "$layouts/"
                ' sh "${config.system.build.swerty}"
              '';
            })
          ];
        };
      };
    };
}
