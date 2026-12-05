# T3 Code for coding agents on the NAS's spare cores, proxied via
# t3dev.lab.nijho.lt (Traefik in docker-lxc). Kept out of default.nix
# because docker-lxc imports that file.
{ ... }:

{
  local.t3code = {
    enable = true;
    host = "0.0.0.0";
  };
  networking.firewall.allowedTCPPorts = [ 3773 ];

  # Parallel agent test runs (`pytest -n auto` = 1 worker per core, ~300 MB
  # each) overflow the 12 GB container and OOM-kill t3code. Cap `-n auto`.
  environment.sessionVariables.PYTEST_XDIST_AUTO_NUM_WORKERS = "4";

  # T3 Code's oom_score_adj=200 outranks 1.7 GB pytest workers (adj=0).
  # Reset both the user manager's adjustment and its default for user services.
  systemd.services."user@1000" = {
    overrideStrategy = "asDropin";
    restartIfChanged = false;
    serviceConfig.OOMScoreAdjust = 0;
  };
  systemd.user.settings.Manager.DefaultOOMScoreAdjust = 0;
}
