# Lock the screen on physical access, without interrupting a headless runner
# just because there hasn't been any keyboard or mouse input.
{ config, lib, pkgs, ... }:

let
  cfg = config.local.tamperLock;
  homeDir = "/Users/${config.system.primaryUser}";
  logDir = "${homeDir}/Library/Logs/tamper-lock";
in
{
  options.local.tamperLock = {
    enable = lib.mkEnableOption "physical tamper-lock agent for headless Macs";

    pollIntervalSeconds = lib.mkOption {
      type = lib.types.numbers.positive;
      default = 1;
      description = "Seconds between checks for lid, power, and external display changes.";
    };
  };

  config = lib.mkIf cfg.enable {
    local.screensaverIdleTime = lib.mkDefault 0;

    # Runs in the GUI login session so it can lock the console user's screen.
    launchd.user.agents.tamper-lock = {
      script = ''
        # s6-log rotates the log itself (1 MB, 3 old files).
        # exec keeps Python as the job's process, so launchd restarts it when it dies.
        exec ${pkgs.python3}/bin/python3 ${./tamper-lock.py} --interval ${toString cfg.pollIntervalSeconds} \
          > >(exec ${pkgs.s6}/bin/s6-log n3 s1000000 ${logDir}) 2>&1
      '';
      serviceConfig = {
        LimitLoadToSessionType = "Aqua";
        RunAtLoad = true;
        KeepAlive = true;
        ThrottleInterval = 5;
        WorkingDirectory = homeDir;
        EnvironmentVariables.PATH = "/usr/sbin:/usr/bin:/bin";
      };
    };
  };
}
