# Nix

On a fresh macOS machine, install [Homebrew](https://brew.sh/) first and put it on PATH for the current shell:

```bash
/bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
eval "$(/opt/homebrew/bin/brew shellenv)"
```

Then install [Determinate Nix](https://github.com/DeterminateSystems/nix-installer?tab=readme-ov-file#determinate-nix-installer) and open a new terminal:

```bash
curl -fsSL https://install.determinate.systems/nix | sh -s -- install
```

For the first switch, name this Mac's entry in `darwinConfigurations` in [`flake.nix`](flake.nix) explicitly, because the current hostname won't match yet.
Activation sets HostName, LocalHostName, and ComputerName to that name.

```bash
sudo nix run nix-darwin -- switch --flake ~/dotfiles/configs/nix-darwin#basnijholt-macbook-pro-m5
```

After that, `darwin-rebuild` finds the configuration by LocalHostName, so in a new terminal use the alias:

```bash
nixswitch
```

## Physical-idle lock on the daily M5

The daily M5 locks on the first observed physical key press, mouse button press, relative movement, or scroll after ten minutes without that input.
This best-effort lock is intended for docked use and supplements the normal macOS auto-lock.
Activity using only the built-in trackpad, especially gestures and scrolling, is unverified and may not reset the idle timer.
Unreadable physical devices, virtual devices, and remapped special keys that do not appear as ordinary physical input do not reset the idle timer.
If the HID manager cannot open, the agent logs one warning and the normal macOS auto-lock stays in effect.

If the physical-idle lock is unavailable, check `~/Library/Logs/tamper-lock.log`.
If the warning mentions Input Monitoring, grant it to the exact Nix Python executable named in the log, not to Bash or another shell.
The grant applies to all scripts run by that interpreter, not just the guard.
The executable path can change when the Nix Python package is updated, so check the new path if the warning returns.
After fixing access, restart the LaunchAgent because it does not retry after a clean exit.

There is no automatic display handoff or physical disconnect on the daily M5.
A process that owns a virtual display cannot guarantee that macOS locks before the final physical output returns if that process crashes.
The daily guard and native lock settings are unchanged.

If you previously enabled the experimental `autoAway` handoff and it was interrupted, recover locally under supervision using a known-good earlier generation without the handoff.
Ensure no old handoff commands can still run and independently confirm the session is genuinely locked before restoring outputs.
With a separate access path, restore the Dell as the usable main before turning off BetterDisplay's `Headless` display.
Only retire `~/Library/Application Support/tamper-lock-pending` after verifying the recovered layout and lock; the current guard does not read or clear that marker.

## Dedicated headless Macs (M1 and M2)

The M1 and M2 share the lean Homebrew configuration in [`headless-dev.nix`](headless-dev.nix).
BetterDisplay is managed manually on the M1; the M2 declares BetterDisplay and MindRoom Chat as casks.

Activation installs missing entries without updating Homebrew, upgrading packages, or running cleanup.
Do not run Homebrew Bundle cleanup manually: other installed tools are intentionally left unmanaged.

## M2 iMessage bridge

The always-on M2 imports imessage.nix to install a pinned official bridge and run it as a user LaunchAgent.
Its database and config.yaml live in ~/Library/Application Support/mautrix-imessage/, outside the Nix store.
Activation generates config.yaml from the pinned bridge's example-config.yaml, the settings in imessage.nix, and secrets/imessage-bridge-secrets.yaml.age, then installs it with mode 0600.
The bridge rewrites config.yaml on start, so activation compares parsed YAML and only replaces the file and restarts the bridge when a setting changed; edit imessage.nix, not config.yaml.
The secret is a YAML fragment with appservice.as_token and appservice.hs_token, which must match configs/nixos/hosts/hetzner-matrix/secrets/imessage-appservice-env.age, and bridge.login_shared_secret, which is as_token: plus the double-puppet as_token from doublepuppet-appservice-env.age.
Rotate or edit it with cd secrets && nix run github:ryantm/agenix -- -e imessage-bridge-secrets.yaml.age, then switch; activation decrypts it with the Mac's SSH host key, so a replacement Mac needs its host key added to secrets/secrets.nix and the file rekeyed with agenix -r.

Apply the Mac configuration with `sudo darwin-rebuild switch --flake ~/dotfiles/configs/nix-darwin#basnijholt-macbook-pro-m2` and apply the server configuration under configs/nixos/hosts/hetzner-matrix too. Run this from a Git checkout so the flake can see shared files under `configs/nixos`.
Grant Full Disk Access to /Users/basnijholt/Library/Application Support/mautrix-imessage/mautrix-imessage in System Settings and allow Messages automation and Contacts access when prompted.
Messages must be signed in, and the Mac user must be logged in after a reboot.
Launchd retries failed starts; logs are launchagent.stdout.log and launchagent.stderr.log in the private directory.
The Mac connects outbound to wss://mindroom.chat/_matrix/client/unstable/fi.mau.as_sync, so no inbound port on the Mac is needed.
Once both services connect, message @imessagebot:mindroom.chat in Element with help.
