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
}
