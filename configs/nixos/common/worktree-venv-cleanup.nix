# Shared by NixOS and nix-darwin. Use the same GNU find and rm on both.
{ pkgs, lib }:

pkgs.writeShellApplication {
  name = "worktree-venv-cleanup";
  runtimeInputs = with pkgs; [
    coreutils
    findutils
    gawk
  ] ++ lib.optionals pkgs.stdenv.hostPlatform.isLinux [ lsof ];
  text = builtins.readFile ./worktree-venv-cleanup.sh;
}
