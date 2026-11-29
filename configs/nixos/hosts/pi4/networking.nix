# Network configuration for Raspberry Pi 4
{ lib, ... }:

{
  networking.hostName = "pi4";
  networking.networkmanager.enable = true;
  networking.nftables.enable = true;
  networking.firewall.enable = true;

  # --- WiFi Power Management ---
  # Disable power saving for server stability
  networking.networkmanager.settings."connection"."wifi.powersave" = 2;

  # --- Never give up on Wi-Fi ---
  # Global default for profiles left at autoconnect-retries=-1 (nmcli's and
  # wifi.nix's default), so it reaches Home-WiFi whether the profile comes
  # from wifi.nix or /etc/NetworkManager. 0 = retry forever instead of 4x.
  # NM still blocks a profile whose activation failed on missing secrets;
  # wifi-watchdog.nix clears that.
  networking.networkmanager.settings."connection"."connection.autoconnect-retries" = 0;

  # The regulatory domain was 00 (WORLD). brcmfmac follows the cfg80211
  # user hint, the same knob Raspberry Pi OS sets in cmdline.txt.
  hardware.wirelessRegulatoryDatabase = true;
  boot.kernelParams = [ "cfg80211.ieee80211_regdom=US" ];

  # --- WiFi Configuration (Secret) ---
  # Import wifi.nix if it exists (contains networking.networkmanager.ensureProfiles...)
  imports = lib.optional (builtins.pathExists ./wifi.nix) ./wifi.nix;
}
