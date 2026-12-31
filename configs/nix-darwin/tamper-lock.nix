{ physicalIdlePython, tamper-lock }:
{ asUser, config, lib, ... }:

let
  homeDir = "/Users/${config.system.primaryUser}";
in
{
  options.local.tamperLock.physicalIdle = lib.mkEnableOption "the lid and ten-minute physical-idle guard";
  options.local.tamperLock.dellStandby = lib.mkEnableOption "Dell standby in the physical-idle guard";
  options.local.tamperLock.suppressChargingDisplayWake = lib.mkEnableOption "the PowerChime workaround for charging display wakes";

  config = lib.mkIf config.local.tamperLock.physicalIdle {
    system.activationScripts.postActivation.text = lib.mkIf config.local.tamperLock.suppressChargingDisplayWake ''
      ${asUser} ${physicalIdlePython.interpreter} -I -S "${tamper-lock}/src" suppress-charging-wake \
        || echo "warning: Tamper Lock could not apply or verify the PowerChime workaround; inspect both preference scopes as the primary user" >&2
    '';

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
      ProgramArguments =
        [ physicalIdlePython.interpreter "-I" "-S" "${tamper-lock}/src" "run" ]
        ++ lib.optional config.local.tamperLock.dellStandby "--dell-standby";
      StandardErrorPath = "${homeDir}/Library/Logs/tamper-lock.log";
    };
  };
}
