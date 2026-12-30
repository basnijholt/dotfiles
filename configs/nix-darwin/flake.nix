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
    tamper-lock.url = "github:basnijholt/tamper-lock/dcc33d824dbe070b875daca74c37624dae1c2db1";
    tamper-lock.flake = false;
  };

  outputs =
    inputs@{
      self,
      nix-darwin,
      nixpkgs,
      nixpkgs-physical-idle-python,
      comin,
      macos-hotkey-app-switcher,
      tamper-lock,
    }:
    let
      cominModule = import ./comin.nix { inherit comin; };
      mkDarwin =
        {
          privacyApps,
          primaryUser,
          extraModules ? [ ],
        }:
        nix-darwin.lib.darwinSystem {
          modules = [
            ./configuration.nix
            cominModule
            ./worktree-venv-cleanup.nix
            macos-hotkey-app-switcher.darwinModules.default
            ./charge-limit.nix
            (import ./tamper-lock.nix {
              inherit tamper-lock;
              physicalIdlePython = nixpkgs-physical-idle-python.legacyPackages.aarch64-darwin.python3;
            })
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
    in
    {
      darwinConfigurations = {
        # M5 Pro
        "basnijholt-macbook-pro-m5" = mkDarwin {
          privacyApps = true;
          primaryUser = "basnijholt";
          extraModules = [
            ./homebrew.nix
            ./ollama.nix
            {
              networking.hostName = "basnijholt-macbook-pro-m5";
              networking.computerName = "basnijholt-macbook-pro-m5";
              homebrew.casks = [ "stats" ];
              homebrew.extraConfig = ''
                cask "basnijholt/tap/back-to-bug", trusted: true # Rolling screen recorder
              '';
              services.macos-hotkey-app-switcher.enable = true;
              local.tamperLock.physicalIdle = true;
              local.tamperLock.dellStandby = true;
              power.sleep.display = 10;
              # Clear persistent settings if the old away profile ran on this Mac.
              power.restartAfterFreeze = false;
              system.defaults.CustomUserPreferences."io.tailscale.ipn.macsys"."AlwaysOn.Enabled" = false;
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
              system.activationScripts.postActivation.text = ''
                # power.sleep.computer only covers idle sleep; closing the lid still sleeps without this.
                # This is global, so on battery it also stays up and rides out short power cuts.
                pmset -a disablesleep 1
              '';
              homebrew.casks = [ "betterdisplay" ];
              # BetterDisplay gives Screen Sharing a display with the lid closed.
              # It starts after login, and its first launch needs Gatekeeper approval.
              launchd.user.agents.betterdisplay = {
                command = "/usr/bin/open -a BetterDisplay";
                serviceConfig.RunAtLoad = true;
              };
              services.macos-hotkey-app-switcher.enable = true;
            }
          ];
        };
        # M2 Pro that stays on with its lid closed, used remotely
        "basnijholt-macbook-pro-m2" = mkDarwin {
          privacyApps = true;
          primaryUser = "basnijholt";
          extraModules = [
            ./headless-dev.nix
            ./imessage.nix
            {
              # Pinned so a name collision on the LAN can't turn it into "-3",
              # which breaks darwin-rebuild's LocalHostName flake lookup
              networking.hostName = "basnijholt-macbook-pro-m2";
              networking.computerName = "basnijholt-macbook-pro-m2";
              system.defaults.CustomUserPreferences."com.apple.PowerChime".ChimeOnNoHardware = true;
              # Try to sustain an existing wake on AC without preventing battery sleep.
              launchd.user.agents.ac-awake.serviceConfig = {
                ProgramArguments = [ "/usr/bin/caffeinate" "-s" ];
                LimitLoadToSessionType = "Aqua";
                KeepAlive = true;
              };
              homebrew = {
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
          extraModules = [
            ./headless-dev.nix
            {
              # Keep the LocalHostName stable for darwin-rebuild's flake lookup.
              networking.hostName = "basnijholt-macbook-air-m1";
              networking.computerName = "basnijholt-macbook-air-m1";
            }
          ];
        };
        # Headless Mac Studio, set up and recovered through a network KVM
        "basnijholt-mac-studio" = mkDarwin {
          privacyApps = true;
          primaryUser = "basnijholt";
          extraModules = [
            ./headless-dev.nix
            # The full tool list, which the M2 also has installed
            ./homebrew.nix
            {
              # headless-dev.nix already declares these
              local.skipCasks = [ "1password" "brave-browser" "google-chrome" "iterm2" "tailscale-app" ];
              # Keep the LocalHostName stable for darwin-rebuild's flake lookup.
              networking.hostName = "basnijholt-mac-studio";
              networking.computerName = "basnijholt-mac-studio";
              # "Start up when power is connected: Always", so a smart plug can turn it
              # on again after a shutdown. Needs macOS 26.5+; nix-darwin has no option.
              system.activationScripts.postActivation.text = ''
                pmset -a autorestartatconnect 1 || echo "autorestartatconnect: not set, needs macOS 26.5+" >&2
              '';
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
