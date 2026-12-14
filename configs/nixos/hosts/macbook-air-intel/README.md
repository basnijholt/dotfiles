# Intel MacBook Air Setup

Configuration for MacBook Air (Retina, 13-inch, 2018/2019) - Model `MacBookAir8,1` (T2 Chip).

## Prerequisites

1.  **Custom NixOS Installer**: You **should** build a custom ISO that includes T2 drivers and firmware tools.
    1.  Build the ISO:
        ```bash
        nix build .#nixosConfigurations.installer-mac.config.system.build.isoImage
        ```
    2.  Flash the resulting ISO from `result/iso/` to a USB drive (e.g., `/dev/sda`):
        ```bash
        sudo dd if=result/iso/nixos-*.iso of=/dev/sdX bs=4M status=progress conv=fsync
        ```
        *⚠️ Replace `/dev/sdX` with your actual USB device identifier (check `lsblk`).*
2.  **T2 Security**: You **must** disable Secure Boot and allow booting from external media.
    -   Boot into Internet Recovery Mode (**Option + Command + R**).
    -   Utilities -> Startup Security Utility.
    -   "No Security" and "Allow booting from external media".

## Installation Steps

### 1. Boot the Installer
Insert the USB drive and hold the **Option (Alt)** key while powering on. Select "EFI Boot".

### 2. Connect to Internet
**WiFi (Requires Firmware Extraction)**
1.  Run the firmware extraction tool:
    ```bash
    sudo get-apple-firmware
    ```
    (Choose **Option 2** to copy from the internal macOS partition).
2.  Reload the WiFi driver:
    ```bash
    sudo modprobe -r brcmfmac_wcc brcmfmac
    sudo modprobe brcmfmac
    ```
3.  Connect using NetworkManager:
    ```bash
    nmcli device wifi list
    nmcli device wifi connect "YOUR_SSID" password "YOUR_PASSWORD"
    ```
    *Note: You might see error messages like `failed to update device address ret -52` in the logs. These can be safely ignored if `nmcli` works.*

Verify connection:
```bash
ping google.com
```

### 3. Install
Switch to root and clone the repo:
```bash
sudo -i
nix-shell -p git
git clone https://github.com/basnijholt/dotfiles /tmp/dotfiles
cd /tmp/dotfiles/configs/nixos
```

Run the installation script:
```bash
./hosts/macbook-air-intel/install.sh
```

### 4. Finish
```bash
reboot
```

## Post-Installation

The installed system uses `hardware.apple-t2.firmware.enable`. The pinned
NixOS hardware module extracts the firmware from Apple’s Sonoma recovery
image at build time. Keep Ethernet connected for the first build. Do not
commit firmware or Wi-Fi credentials. The manual extraction instructions
above concern the installer, not the installed system.

On the installed system, use `nmcli device wifi list`, then
`nmcli --ask device wifi connect "YOUR_SSID"`. Verify `nmcli device status`
and change the initial user password with `passwd`.

## Headless by default, Hyprland on demand

Leave the boot menu alone for the normal headless system. For a graphical
login, hold Space as systemd-boot starts and choose **NixOS (desktop)**.
The desktop uses GDM and Hyprland (UWSM) with the internal 2560×1600 display
at 2× scale. The ordinary entry uses the same disk, Wi-Fi profile and SSH keys.

To try the desktop from the headless system without changing the boot default:

```bash
sudo /nix/var/nix/profiles/system/specialisation/desktop/bin/switch-to-configuration test
```

Save work and log out of the desktop before returning to headless. From SSH
or a text console, run:

```bash
sudo /nix/var/nix/profiles/system/bin/switch-to-configuration test
```

The Command keys act as Super. Command+Space opens the launcher, Command+Return
opens Ghostty, Command+B opens Brave, Command+E opens Files, Command+L locks,
and Command+Shift+M ends the session. The laptop uses `/etc/hypr/air.conf`
without changing the PC's dotfiles. Reverting system generations does not
undo changes to files in your home directory.

## COSMIC trial

Choose **NixOS (cosmic)** for a floating desktop with COSMIC Greeter. The
normal boot remains headless; **NixOS (desktop)** still starts Hyprland.
Only COSMIC uses the newer desktop packages and the app-aware xremap service.
The service watches the installed user's Wayland socket (UID 1000); it does
not add the account to input groups. To stop it for troubleshooting run
`sudo systemctl stop air-command.path air-command.service`.

- Command+Space opens the launcher. Command+Tab switches windows, not apps.
- Command+C/V/Z translate to copy, paste and undo in regular apps. Ghostty
  uses Ctrl+Shift+C/V. Physical Control+C remains available for interrupts.
- Control+Option+arrows snap directionally. U/I/J/K issue two moves for
  corners from a floating window; Return maximizes. Repeated snaps depend
  on COSMIC's current window state. No custom thirds or centering.
- Control+Option+Shift plus an app key focuses a matching window or launches
  the app. See `cosmic-keys.nix` for aliases. Missing apps notify instead.
  Existing per-user COSMIC settings take precedence over the system defaults.

## Lid close and idle power

On this Air the T2 USB controller failed to resume from deep sleep, taking
out the internal keyboard and trackpad. Closing the lid now requests a
screen lock instead of suspend on battery and AC (docked: ignored).
Logind idle suspend and COSMIC's AC and battery suspend timers are off.
Screen blanking is separate. Manual suspend can still trigger the failure.
Shut the laptop down before putting it in a bag: the closed lid does not
put it to sleep. Per-user COSMIC power settings override the defaults.
