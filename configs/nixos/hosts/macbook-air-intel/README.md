# Intel MacBook Air (A1932, T2)

The installed system and the installer use `nixos-hardware` to extract Broadcom
Wi-Fi and Bluetooth firmware from an Apple recovery image at build time.
Neither requires an existing macOS partition. Keep the ISO private: it contains
Apple firmware. Do not commit firmware or Wi-Fi credentials.

## Fresh installation

1. In macOS Recovery (Option+Command+R), open Startup Security Utility, select
   **No Security**, and allow booting from external media.
2. From `configs/nixos` on a Linux builder, run
   `nix build .#nixosConfigurations.installer-mac.config.system.build.isoImage`.
   Write the image in `result/iso/` to a USB drive. Hold Option at power-on
   and choose **EFI Boot**.
3. Connect Ethernet or use `nmcli --ask device wifi connect "YOUR_SSID"`.
   Check connectivity with `nmcli device status`.
4. **The install script erases `/dev/nvme0n1` and reboots automatically.**
   Back up your data and verify the target with `lsblk` before proceeding.

```bash
sudo -i
git clone https://github.com/basnijholt/dotfiles /tmp/dotfiles
cd /tmp/dotfiles/configs/nixos
./hosts/macbook-air-intel/install.sh
```

After reboot, change the initial password with `passwd`. Connect to Wi-Fi again
on the installed system; the live ISO's network profile is not copied.
If the first dotfiles checkout failed while offline, reconnect and run
`sudo systemctl restart home-manager-basnijholt.service`.

## Headless by default, COSMIC or KDE Plasma on demand

Leave the boot menu alone for the normal headless system. For a floating
desktop, hold Space as systemd-boot starts and choose **NixOS (cosmic)**
or **NixOS (plasma)**. Plasma uses SDDM and a Wayland session. All three
entries share the same disk, Wi-Fi profile and SSH keys. Only the desktops
start a graphical greeter and the app-aware xremap service.
Comin applies updates only in headless mode so an update cannot switch a
running desktop back to headless. All three modes use zram for swap, with a
logical capacity of 50% of RAM.

The service watches the installed user's Wayland socket (UID 1000); it does
not add the account to input groups. To stop it for troubleshooting run
`sudo systemctl stop air-command.path air-command.service`.

- Command+Space opens the launcher (KRunner on Plasma). Command+Tab switches
  windows, not apps. Command+Return opens Ghostty.
- Command+C/V/Z translate to copy, paste and undo in regular apps. Ghostty
  uses Ctrl+Shift+C/V. Physical Control+C remains available for interrupts.
- Control+Option+arrows snap directionally. With the same modifiers,
  U/I/J/K snap to corners and Return maximizes. Plasma uses native KWin
  actions; COSMIC issues two moves, so results depend on the window state.
- Control+Option+Shift plus an app key focuses a matching window or launches
  the app. For example, **Control+Option+Shift+M** opens the MindRoom Chat
  Electron app, installed on both desktops. See `air-apps.nix` for aliases.
  Missing apps notify instead.
  Existing per-user COSMIC settings take precedence over the system defaults.

## Lid close and idle power

On this Air the T2 USB controller failed to resume from deep sleep, taking
out the internal keyboard and trackpad. Closing the lid now requests a
screen lock instead of suspend on battery and AC (docked: ignored).
Logind and COSMIC idle suspend are off. Plasma enforces the same lid and
idle policy in PowerDevil on AC, battery and low battery. This does not
change the separate critical-battery action.
Screen blanking is separate. Manual suspend can still trigger the failure.
Shut the laptop down before putting it in a bag: the closed lid does not
put it to sleep. Per-user COSMIC power settings override the defaults.
