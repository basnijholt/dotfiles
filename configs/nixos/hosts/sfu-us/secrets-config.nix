{ ... }:

{
  age.identityPaths = [ "/etc/ssh/ssh_host_ed25519_key" ];
  age.secrets.livekit-keys-us = {
    file = ../hetzner-matrix/secrets/livekit-keys-us.age;
    owner = "livekit";
    group = "livekit";
    mode = "0400";
  };
}
