# Recipients for agenix secrets used by the nix-darwin hosts.
let
  bas = (import ../../nixos/common/ssh-keys.nix).userKeys.bas;
  # /etc/ssh/ssh_host_ed25519_key.pub on basnijholt-macbook-pro-m2
  m2Host = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAC85C+EQzIoHIVDOsfiQSBVad2rRP/wfm7YLLtWmKnt";
in
{
  "imessage-bridge-secrets.yaml.age".publicKeys = [ bas m2Host ];
}
