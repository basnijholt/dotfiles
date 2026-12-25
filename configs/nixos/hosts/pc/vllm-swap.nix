{ pkgs, ... }:

let
  vllmSwap = "/var/lib/vllm-swap/current/bin/vllm-swap";
  cleanupVllmSwap = pkgs.writeShellScript "cleanup-vllm-swap" ''
    if [[ -x ${vllmSwap} ]]; then
      exec ${vllmSwap} cleanup
    fi
  '';
in
{
  systemd.tmpfiles.rules = [ "d /var/lib/vllm-swap 0750 basnijholt users - -" ];

  systemd.services.llama-swap = {
    # Retry with Docker after a late NFS mount. Requisite checks Docker without
    # pulling it back in immediately and bypassing its restart delay.
    wantedBy = [ "docker.service" ];
    after = [ "docker.service" ];
    requisite = [ "docker.service" ];
    path = [ pkgs.docker ];
    serviceConfig = {
      RuntimeDirectory = "llama-swap-vllm";
      RuntimeDirectoryMode = "0750";
      RuntimeDirectoryPreserve = "restart";
      ExecStopPost = cleanupVllmSwap;
      TimeoutStopSec = "240s";
    };
  };
}
