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

  # The normal boot stays headless. Graphical sessions are opt-in.
  specialisation.desktop.configuration = import ./desktop.nix;

  # Deep sleep breaks the T2 USB controller on resume. Keep manual power
  # actions available, but lock instead of suspending on lid close.
  services.logind.settings.Login = {
    HandleLidSwitch = "lock";
    HandleLidSwitchExternalPower = "lock";
    HandleLidSwitchDocked = "ignore";
    IdleAction = "ignore";
  };

  # COSMIC has idle timers independent of logind. Preserve display blanking
  # and screen locking; only disable its two automatic suspend timers.
  specialisation.cosmic.configuration = {
    imports = [ ./cosmic.nix ];
    environment.systemPackages = [
      (pkgs.runCommand "air-cosmic-idle-defaults" { } ''
        dir=$out/share/cosmic/com.system76.CosmicIdle/v1
        mkdir -p "$dir"
        echo None > "$dir/suspend_on_battery_time"
        echo None > "$dir/suspend_on_ac_time"
      '')
    ];
  };

  # The T2 module extracts Broadcom firmware from a pinned Apple recovery image.
  # No macOS partition or writable firmware overlay is required at boot.
  hardware.apple-t2.firmware.enable = true;

  # This host's first Home Manager activation clones dotfiles over HTTPS.
  systemd.services.home-manager-basnijholt = {
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];
  };
}
