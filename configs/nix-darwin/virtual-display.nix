{ eligible }:
{ config, lib, pkgs, ... }:
let
  cfg = config.local.virtualDisplay;
  helper = pkgs.stdenv.mkDerivation {
    pname = "virtual-display";
    version = "1";
    dontUnpack = true;
    strictDeps = true;
    buildPhase = ''
      runHook preBuild
      clang -fobjc-arc -Wall -Wextra -Werror -framework Foundation -framework CoreGraphics \
        ${./virtual-display.m} -o virtual-display
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      install -Dm755 virtual-display "$out/bin/virtual-display"
      runHook postInstall
    '';
    meta.license = lib.licenses.mit;
  };
  login = pkgs.writeShellScript "virtual-display-login" ''
    if [ "$(/usr/bin/id -un)" = "$2" ]; then
      exec "${helper}/bin/virtual-display" "$@"
    else
      # Keep the secondary user's BetterDisplay start one-shot, even if open fails.
      /usr/bin/open -a BetterDisplay || true
    fi
  '';
in
{
  options.local.virtualDisplay.enable = lib.mkEnableOption "the native Nix 5K display for the primary user's login instead of BetterDisplay";

  config = {
    assertions = [
      {
        assertion = !cfg.enable || eligible;
        message = "local.virtualDisplay.enable is only supported on the personal M1, M2 and M5 headless profiles.";
      }
    ];

    # Build the helper for an additive trial without opting in to the login agent.
    system.build.virtualDisplay = lib.mkIf eligible helper;
    launchd.user.agents.virtual-display = lib.mkIf (cfg.enable && eligible) {
      serviceConfig = {
        ProgramArguments = [ "${login}" "hold" config.system.primaryUser ];
        LimitLoadToSessionType = "Aqua";
        RunAtLoad = true;
        KeepAlive.SuccessfulExit = false;
        ThrottleInterval = 30;
      };
    };
  };
}
