{ lib, pkgs, ... }:

let
  glimmerTurbo = "/var/lib/glimmer-turbo/current/bin/glimmer-turbo";
  cleanupGlimmerTurbo = pkgs.writeShellScript "cleanup-glimmer-turbo" ''
    if [[ -x ${glimmerTurbo} ]]; then
      exec ${glimmerTurbo} cleanup
    fi
  '';
in
{
  systemd.tmpfiles.rules = [ "d /var/lib/glimmer-turbo 0750 basnijholt users - -" ];

  # Keep every Turbo image, including rebuilds and untagged images in use by a launcher.
  virtualisation.docker.autoPrune.flags = [
    "--all"
    "--filter=label!=turbo.sha"
  ];

  systemd.services.llama-swap = {
    # Docker and RuntimeDirectory are already provided by vllm-swap.nix.
    path = [
      pkgs.coreutils
      pkgs.socat
      pkgs.util-linux.bin
    ];
    serviceConfig.ExecStopPost = lib.mkBefore [ "-${cleanupGlimmerTurbo}" ];
  };
}
