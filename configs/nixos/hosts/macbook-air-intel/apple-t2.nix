# Shared by the installed Air and its live installer.
{ ... }:
{
  # Extract Broadcom Wi-Fi and Bluetooth firmware from Apple's recovery image
  # at build time. Neither system needs a local macOS partition.
  hardware.apple-t2.firmware.enable = true;
  hardware.enableRedistributableFirmware = true;
  networking.networkmanager.enable = true;
}
