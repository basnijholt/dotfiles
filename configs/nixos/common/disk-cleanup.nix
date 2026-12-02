# Disk cleanup defaults shared by hosts.
{ config, lib, pkgs, ... }:

let
  cleanup = import ./worktree-venv-cleanup.nix { inherit lib pkgs; };
in
{
  nix.gc = {
    automatic = lib.mkDefault true;
    dates = lib.mkDefault "daily";
    options = lib.mkDefault "--delete-older-than 30d";
  };

  nix.settings = {
    min-free = lib.mkDefault (2 * 1024 * 1024 * 1024);
    max-free = lib.mkDefault (6 * 1024 * 1024 * 1024);
  };

  virtualisation.docker.autoPrune = lib.mkIf config.virtualisation.docker.enable {
    enable = lib.mkDefault true;
    dates = lib.mkDefault "weekly";
    flags = lib.mkDefault [ "--all" ];
  };

  systemd.services.worktree-venv-cleanup = {
    description = "Remove idle Git worktree virtual environments";
    serviceConfig = {
      Type = "oneshot";
      User = config.users.users.basnijholt.name;
      ExecStart = lib.getExe cleanup;
      Nice = 19;
      IOSchedulingClass = "idle";
    };
  };

  systemd.timers.worktree-venv-cleanup = {
    wantedBy = [ "timers.target" ];
    timerConfig.OnCalendar = "daily";
    timerConfig.Persistent = true;
  };
}
