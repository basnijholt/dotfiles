{ comin }:
{ pkgs, ... }:

let
  sshKeys = import ../nixos/common/ssh-keys.nix;
  cominAllowedSigners = pkgs.writeText "comin-allowed-signers" ''
    bas@nijho.lt namespaces="git" ${sshKeys.userKeys.bas}
  '';
in
{
  imports = [ comin.darwinModules.comin ];

  services.comin = {
    enable = true;
    # Use the flake package, not the older pkgs.comin preferred by the module.
    package = comin.packages.aarch64-darwin.comin.overrideAttrs (old: {
      patches = (old.patches or [ ]) ++ [
        (pkgs.fetchurl {
          # Let activation continue when nix-darwin reloads the daemon (#231).
          url = "https://github.com/nlewo/comin/commit/a39dafc9bcbfe9bfd71a9485109b77a3393b145f.patch";
          hash = "sha256-hYSkeAZky2oWVRzlGuuESkj1QDfx5qmTWS2SrXwXHw8=";
        })
      ];
    });
    repositorySubdir = "configs/nix-darwin";
    sshAllowedSignersPath = "${cominAllowedSigners}";
    exporter.listen_address = "127.0.0.1";
    grpc.unix_socket_group = "admin";
    remotes = [
      {
        name = "origin";
        url = "https://github.com/basnijholt/dotfiles.git";
        branches.main.name = "main";
        branches.testing.name = "";
      }
    ];
  };
}
