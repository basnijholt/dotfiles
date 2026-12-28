{ physicalIdlePython }:
{ config, lib, ... }:

let
  homeDir = "/Users/${config.system.primaryUser}";
in
{
  options.local.tamperLock.physicalIdle = lib.mkEnableOption "the lid and ten-minute physical-idle guard";

  config = lib.mkIf config.local.tamperLock.physicalIdle {
    power.sleep.display = 10;
    # Runs after the user LaunchAgents have been loaded, including on Comin switches.
    system.activationScripts.power.text = lib.mkAfter "pmset -a disablesleep 0\n";

    # Runs in the GUI login session so it can lock the console user's screen.
    launchd.user.agents.tamper-lock.serviceConfig = {
      LimitLoadToSessionType = "Aqua";
      RunAtLoad = true;
      # By default launchd throttles agents, which makes the hardware checks too slow on a busy Mac.
      ProcessType = "Interactive";
      KeepAlive = true;
      ThrottleInterval = 5;
      WorkingDirectory = homeDir;
      EnvironmentVariables.PATH = "/usr/sbin:/usr/bin:/bin";
      # Launch Python directly so macOS attributes Input Monitoring to it, not Bash.
      ProgramArguments = [ physicalIdlePython.interpreter "-I" "-S" "${./tamper-lock.py}" ];
      StandardErrorPath = "${homeDir}/Library/Logs/tamper-lock.log";
    };
  };
}
