# Lock on lid open, AC disconnect, or a new physical display, keyboard, mouse, or Thunderbolt dock.
# This is best-effort reactive polling, not a security boundary.
# The first frame or input can get through, and attachments between polls can be missed.
# Reconnects may lock the session.
{ config, lib, pkgs, ... }:

let
  homeDir = "/Users/${config.system.primaryUser}";
  logDir = "${homeDir}/Library/Logs/tamper-lock";
in
{
  options.local.tamperLock.enable = lib.mkEnableOption "physical tamper-lock agent for headless Macs";

  config = lib.mkIf config.local.tamperLock.enable {
    local.screensaverIdleTime = lib.mkDefault 0;

    # Runs in the GUI login session so it can lock the console user's screen.
    launchd.user.agents.tamper-lock = {
      script = ''
        # s6-log rotates the log itself (1 MB, 3 old files).
        # exec keeps Python as the job's process, so launchd restarts it when it dies.
        exec ${pkgs.python3}/bin/python3 ${./tamper-lock.py} \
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
