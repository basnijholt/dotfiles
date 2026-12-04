# PC-specific packages (GUI apps, CUDA tools)
{ pkgs, ... }:

{
  environment.systemPackages = with pkgs; [
    _1password-gui
    code-cursor
    cryptomator
    cudatoolkit
    dropbox
    filebot
    handbrake
    inkscape
    llama-cpp
    moonlight-qt
    mullvad-vpn
    nvtop
    obs-studio
    obsidian
    ollama
    qbittorrent
    rust-analyzer
    signal-desktop
    slack
    spotify
    strata
    telegram-desktop
    tor-browser
    vlc
    winetricks
  ];
}
