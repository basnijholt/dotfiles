# The launchd counterpart to configs/nixos/common/disk-cleanup.nix.
{ config, lib, pkgs, ... }:

let
  user = config.system.primaryUser;
  homeDir = "/Users/${user}";
  logFile = "${homeDir}/Library/Logs/worktree-venv-cleanup.log";
  cleanup = import ../nixos/common/worktree-venv-cleanup.nix { inherit lib pkgs; };
in
{
  launchd.user.agents.worktree-venv-cleanup = lib.mkIf (user == "basnijholt") {
    serviceConfig = {
      ProgramArguments = [ (lib.getExe cleanup) ];
      StartCalendarInterval = { Hour = 3; Minute = 0; };
      ProcessType = "Background";
      Nice = 19;
      LowPriorityIO = true;
      StandardOutPath = logFile;
      StandardErrorPath = logFile;
    };
  };
}
