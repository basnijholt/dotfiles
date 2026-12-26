# Headless mode locks on lid open, AC disconnect, or display, keyboard, mouse, or Thunderbolt dock attach/detach.
# Headless polling can miss changes between polls, and reconnects may lock the session.
# Physical-idle mode locks on resumed physical input or the same hardware changes after the configured idle period.
# With a working pointer tap, an open lid, AC, and no external display, physical-idle mode holds off auto-lock.
# At the idle threshold, it turns off the backlight once no app reports a Video Wake Lock.
# Both are best effort: the first frame or input can get through.
{ config, lib, pkgs, ... }:

let
  cfg = config.local.tamperLock;
  homeDir = "/Users/${config.system.primaryUser}";
  logDir = "${homeDir}/Library/Logs/tamper-lock";
in
{
  options.local.tamperLock.enable = lib.mkEnableOption "physical tamper-lock agent for headless Macs";
  options.local.tamperLock.physicalIdleSeconds = lib.mkOption {
    type = lib.types.nullOr lib.types.ints.positive;
    default = null;
    description = ''
      Lock on resumed physical input or hardware changes after this many idle seconds, or null to disable this mode.
      With a working pointer event tap, the lid open, AC connected, and no external display, hold off auto-lock from halfway through the idle period.
      At the idle threshold, turn off the built-in backlight once a check confirms that no app reports a Video Wake Lock.
    '';
  };
  options.local.tamperLock.physicalIdlePython = lib.mkOption {
    type = lib.types.package;
    default = pkgs.python3;
    defaultText = lib.literalExpression "pkgs.python3";
    description = "Python package used to launch the physical-idle guard.";
  };

  config = {
    local.screensaverIdleTime = lib.mkIf cfg.enable (lib.mkDefault 0);

    # Runs in the GUI login session so it can lock the console user's screen.
    launchd.user.agents.tamper-lock = lib.mkIf (cfg.enable || cfg.physicalIdleSeconds != null) {
      # Headless mode takes precedence if both options are set.
      script = lib.mkIf cfg.enable ''
        # s6-log rotates the log itself (1 MB, 3 old files).
        # exec keeps Python as the job's process for launchd supervision.
        exec ${pkgs.python3}/bin/python3 ${./tamper-lock.py} \
          > >(exec ${pkgs.s6}/bin/s6-log n3 s1000000 ${logDir}) 2>&1
      '';
      serviceConfig = {
        LimitLoadToSessionType = "Aqua";
        RunAtLoad = true;
        # By default launchd throttles agents, which makes the hardware checks too slow on a busy Mac.
        ProcessType = "Interactive";
        # A missing Input Monitoring grant exits cleanly instead of retrying forever.
        KeepAlive = if cfg.enable then true else { SuccessfulExit = false; };
        ThrottleInterval = 5;
        WorkingDirectory = homeDir;
        EnvironmentVariables.PATH = "/usr/sbin:/usr/bin:/bin";
        # Launch Python directly so macOS attributes Input Monitoring to it, not Bash.
        ProgramArguments = lib.mkIf (!cfg.enable) [
          cfg.physicalIdlePython.interpreter
          "-I"
          "-S"
          "${./tamper-lock.py}"
          "--physical-idle-seconds"
          (toString cfg.physicalIdleSeconds)
        ];
        StandardErrorPath = lib.mkIf (!cfg.enable) "${homeDir}/Library/Logs/tamper-lock.log";
      };
    };
  };
}
