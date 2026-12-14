{ pkgs, ... }:

{
  imports = [
    # Optional modules (Tier 2)
    # Note: Intel MacBook Air
    ../../optional/virtualization.nix
    ./apple-t2.nix

    # Host-specific modules (Tier 3)
    ./networking.nix
  ];

  # The normal boot stays headless. Only the desktop entry starts a greeter.
  specialisation.desktop.configuration = import ./desktop.nix;

  services.logind = {
    lidSwitch = "suspend";
    lidSwitchExternalPower = "ignore";
    settings.Login = {
      IdleAction = "suspend";
      IdleActionSec = "30m";
    };
  };

  # --- Power Management for Headless Server ---
  # Goal: Sleep aggressively on battery, NEVER sleep on AC.
  # 1. logind (above) handles battery behavior (suspend on lid/idle).
  # 2. This udev rule + service inhibits sleep whenever AC is connected.
  systemd.services.ac-idle-block = {
    description = "Inhibit idle suspend when on AC";
    serviceConfig.ExecStart = "${pkgs.systemd}/bin/systemd-inhibit --what=idle --who=ac-udev --mode=block sleep infinity";
  };

  services.udev.extraRules = ''
    SUBSYSTEM=="power_supply", ATTR{online}=="1", RUN+="${pkgs.systemd}/bin/systemctl start ac-idle-block.service"
    SUBSYSTEM=="power_supply", ATTR{online}=="0", RUN+="${pkgs.systemd}/bin/systemctl stop ac-idle-block.service"
  '';

  # The T2 module extracts Broadcom firmware from a pinned Apple recovery image.
  # No macOS partition or writable firmware overlay is required at boot.
  hardware.apple-t2.firmware.enable = true;

  # This host's first Home Manager activation clones dotfiles over HTTPS.
  systemd.services.home-manager-basnijholt = {
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];
  };
}
