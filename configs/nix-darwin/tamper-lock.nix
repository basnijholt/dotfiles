# Headless mode locks on lid open, AC disconnect, or attachment of a display, keyboard, mouse, or Thunderbolt dock.
# Headless polling can miss attachments between polls, and reconnects may lock the session.
# Physical-idle mode locks only on resumed physical input after the configured idle period.
# Both are best effort: the first frame or input can get through.
{ config, lib, pkgs, ... }:

let
  cfg = config.local.tamperLock;
  homeDir = "/Users/${config.system.primaryUser}";
  logDir = "${homeDir}/Library/Logs/tamper-lock";
  # Keep headless tamper protection if both options are set.
  physicalArg = lib.optionalString (!cfg.enable && cfg.physicalIdleSeconds != null)
    " --physical-idle-seconds ${toString cfg.physicalIdleSeconds}";
in
{
  options.local.tamperLock.enable = lib.mkEnableOption "physical tamper-lock agent for headless Macs";
  options.local.tamperLock.physicalIdleSeconds = lib.mkOption {
    type = lib.types.nullOr lib.types.ints.positive;
    default = null;
    description = "Lock on resumed physical input after this many idle seconds, or null to disable this mode.";
  };

  config = {
    local.screensaverIdleTime = lib.mkIf cfg.enable (lib.mkDefault 0);

    # Runs in the GUI login session so it can lock the console user's screen.
    launchd.user.agents.tamper-lock = lib.mkIf (cfg.enable || cfg.physicalIdleSeconds != null) {
      script = ''
        # s6-log rotates the log itself (1 MB, 3 old files).
        # exec keeps Python as the job's process for launchd supervision.
        exec ${pkgs.python3}/bin/python3 ${./tamper-lock.py}${physicalArg} \
          > >(exec ${pkgs.s6}/bin/s6-log n3 s1000000 ${logDir}) 2>&1
      '';
      serviceConfig = {
        LimitLoadToSessionType = "Aqua";
        RunAtLoad = true;
        # A missing Input Monitoring grant exits cleanly instead of retrying forever.
        KeepAlive = if cfg.enable then true else { SuccessfulExit = false; };
        ThrottleInterval = 5;
        WorkingDirectory = homeDir;
        EnvironmentVariables.PATH = "/usr/sbin:/usr/bin:/bin";
      };
    };
  };
}
