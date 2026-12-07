# flake.nix
{
  description = "Darwin configuration";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    nix-darwin.url = "github:LnL7/nix-darwin";
    nix-darwin.inputs.nixpkgs.follows = "nixpkgs";
    macos-hotkey-app-switcher.url = "github:basnijholt/macos-hotkey-app-switcher";
    macos-hotkey-app-switcher.inputs.nixpkgs.follows = "nixpkgs";
    ragenix.url = "github:yaxitech/ragenix";
    ragenix.inputs.nixpkgs.follows = "nixpkgs";
    dotfiles-secrets = {
      url = "git+ssh://git@github.com/basnijholt/dotfiles-secrets";
      flake = false;
    };
  };

  outputs =
    inputs@{
      self,
      nix-darwin,
      nixpkgs,
      macos-hotkey-app-switcher,
      ragenix,
      dotfiles-secrets,
    }:
    let
      # Home secrets (~/.ssh, tokens) from dotfiles-secrets, plus an
      # authorized_keys generated from the public key list.
      basSecrets = groups: {
        local.homeSecrets.groups = groups;
        users.users.basnijholt.openssh.authorizedKeys.keys =
          (import ../nixos/common/ssh-keys.nix).sshKeys;
      };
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
            ragenix.darwinModules.default
            "${dotfiles-secrets}/module.nix"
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
        # Pilot: dev tokens only. Full set: (basSecrets [ "ssh" "dev" "terraform" ])
        { local.homeSecrets.groups = [ "dev" ]; }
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
            # TODO: enable once its host key is in dotfiles-secrets/secrets.nix (offline 2026-12-06)
            # (basSecrets [ "ssh" "dev" ])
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
            (basSecrets [ "ssh" "dev" ])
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
          ];
        };
      };
    };
}
