# flake.nix
{
  description = "Darwin configuration";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    nix-darwin.url = "github:LnL7/nix-darwin";
    nix-darwin.inputs.nixpkgs.follows = "nixpkgs";
    macos-hotkey-app-switcher.url = "github:basnijholt/macos-hotkey-app-switcher";
    macos-hotkey-app-switcher.inputs.nixpkgs.follows = "nixpkgs";
  };

  outputs =
    inputs@{
      self,
      nix-darwin,
      nixpkgs,
      macos-hotkey-app-switcher,
    }:
    let
      mkDarwin =
        {
          privacyApps,
          primaryUser,
          extraModules ? [ ],
        }:
        nix-darwin.lib.darwinSystem {
          modules = [
            ./configuration.nix
            ./homebrew.nix
            ./t3code.nix
            ./paseo.nix
            ./worktree-venv-cleanup.nix
            macos-hotkey-app-switcher.darwinModules.default
            ./charge-limit.nix
            ./tamper-lock.nix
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
        {
          networking.hostName = "basnijholt-macbook-pro-m5";
          networking.computerName = "basnijholt-macbook-pro-m5";
          services.macos-hotkey-app-switcher.enable = true;
          local.t3code = {
            enable = true;
            host = "100.64.0.39";
          };
          local.paseo = {
            enable = true;
            host = "100.64.0.39";
          };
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
              # Undo persistent away-mode settings without zapping BetterDisplay.
              power.sleep.display = 10;
              power.restartAfterFreeze = false;
              system.activationScripts.power.text = nixpkgs.lib.mkAfter "pmset -a disablesleep 0\n";
              system.defaults.CustomUserPreferences."io.tailscale.ipn.macsys"."AlwaysOn.Enabled" = false;
              homebrew.casks = [ "betterdisplay" ];
            }
          ];
        };
        # Enter: sudo darwin-rebuild switch --flake ~/dotfiles/configs/nix-darwin#basnijholt-macbook-pro-m5-headless
        # Return: nixswitch (LocalHostName stays basnijholt-macbook-pro-m5).
        "basnijholt-macbook-pro-m5-headless" = mkDarwin {
          privacyApps = true;
          primaryUser = "basnijholt";
          extraModules = m5Common ++ [
            ./always-on.nix
            {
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
            ./always-on.nix
            {
              networking.hostName = "basnijholt-macbook-pro-m5-2";
              networking.computerName = "basnijholt-macbook-pro-m5-2";
              # Unlike the M2, turn the display off after 10 min idle so the screen
              # locks. The Mac itself stays awake and reachable over SSH. Wake the
              # display with `caffeinate -u -t 1` before taking a screenshot over SSH.
              power.sleep.display = nixpkgs.lib.mkForce 10;
              services.macos-hotkey-app-switcher.enable = true;
              local.t3code = {
                enable = true;
                host = "100.64.0.17";
              };
            }
          ];
        };
        # M2 Pro that stays on with its lid closed, used remotely
        "basnijholt-macbook-pro-m2" = mkDarwin {
          privacyApps = true;
          primaryUser = "basnijholt";
          extraModules = [
            ./always-on.nix
            ./imessage.nix
            {
              # Pinned so a name collision on the LAN can't turn it into "-3",
              # which breaks darwin-rebuild's LocalHostName flake lookup
              networking.hostName = "basnijholt-macbook-pro-m2";
              networking.computerName = "basnijholt-macbook-pro-m2";
              local.tamperLock.enable = true;
              services.macos-hotkey-app-switcher.enable = true;
              local.t3code = {
                enable = true;
                host = "100.64.0.27";
              };
              local.paseo = {
                enable = true;
                host = "100.64.0.27";
              };
            }
          ];
        };
        # Headless M1 Air; the shared charge limit skips unsupported macOS versions.
        "basnijholt-macbook-air-m1" = mkDarwin {
          privacyApps = false;
          primaryUser = "basnijholt";
          extraModules = [
            ./always-on.nix
            {
              # Keep the LocalHostName stable for darwin-rebuild's flake lookup.
              networking.hostName = "basnijholt-macbook-air-m1";
              networking.computerName = "basnijholt-macbook-air-m1";
              local.tamperLock.enable = true;
              homebrew = {
                brews = nixpkgs.lib.mkForce [ ];
                taps = nixpkgs.lib.mkForce [ ];
                extraConfig = nixpkgs.lib.mkForce "";
                # Keep the manual ~/Applications/BetterDisplay.app (4.3.7):
                # the 5.3.3 cask is incompatible with macOS 26.2. The shared
                # login agent still opens the existing app.
                casks = nixpkgs.lib.mkForce [
                  "1password"
                  "brave-browser"
                  "google-chrome"
                  "iterm2"
                  "tailscale-app"
                ];
                onActivation = {
                  autoUpdate = nixpkgs.lib.mkForce false;
                  cleanup = nixpkgs.lib.mkForce "none";
                  extraFlags = nixpkgs.lib.mkForce [ ];
                  upgrade = nixpkgs.lib.mkForce false;
                };
              };
            }
          ];
        };
        # Marcella's M5 MacBook Air
        "marcellas-macbook-air" = mkDarwin {
          privacyApps = true;
          primaryUser = "marcellaholm";
          extraModules = [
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
