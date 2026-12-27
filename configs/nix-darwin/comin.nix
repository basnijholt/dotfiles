{ comin }:
{ lib, pkgs, ... }:

let
  sshKeys = import ../nixos/common/ssh-keys.nix;
  cominAllowedSigners = pkgs.writeText "comin-allowed-signers" ''
    bas@nijho.lt namespaces="git" ${sshKeys.userKeys.bas}
  '';
in
{
  imports = [ comin.darwinModules.comin ];

  # Use the host Nix so Comin can read the signing key format installed by Determinate.
  launchd.daemons.comin.serviceConfig.EnvironmentVariables.PATH = lib.mkForce "${lib.makeBinPath [
    pkgs.git
    pkgs.openssh
  ]}:/nix/var/nix/profiles/default/bin";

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
        # Keep the matching Darwin deployment resumable when v0.15.0 loads the store (#250).
        ./comin-darwin-resume.patch
        (pkgs.fetchurl {
          # Keep the newest generation during preemption (#271).
          url = "https://github.com/nlewo/comin/commit/054c75e88d63fa9f11cf69cd93e8e9e7f21b6ae5.patch";
          hash = "sha256-eGsAvzREOEcgwxlGb4av68Av7d/ZxJW2agf2V7PNmzE=";
        })
      ];
      doCheck = true;
      checkPhase = ''
        runHook preCheck
        go test -v -vet=off -timeout 30s \
          -run '^(TestDeployerResumesInterruptedDeployment|TestDeployAfterRestartWithRunningDeployment|TestLoadFailsInterruptedDeployment|TestBuilderPreemption|TestBuilderPreemptedBuildIsCanceledNotFailed)$' \
          ./internal/deployer ./internal/store ./internal/builder
        runHook postCheck
      '';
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
