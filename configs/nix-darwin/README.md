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

### Optional guarded display handoff

`local.tamperLock.autoAway` is **off by default** and is only for the daily `basnijholt-macbook-pro-m5` profile in [`flake.nix`](flake.nix), not the headless profile.
Do not enable it unattended; activation and hardware acceptance need separate approval.
It needs the existing Input Monitoring grant, a closed lid on AC, and your own active and unlocked Aqua console.
Start with `DELL U4025QW` as the sole usable main display and `Headless` defined in BetterDisplay as an independent desktop, switched off and not mirroring.
BetterDisplay must already be running with CLI integration and a compatible Pro license.
The read-only BetterDisplay command `get -objectType=virtualScreen -name=Headless -associated '-targetName=DELL U4025QW'` must return `off`.
An association, failed read, or unexpected answer blocks the handoff before any display write; the guard does not edit associations, privacy, or power settings.
In a supervised trial, BetterDisplay 5.4.1 disconnected `Headless` shortly after it appeared because the associated Dell was connected; the handoff did not succeed.
A working handoff with this prerequisite has **not** been verified on hardware.

The guard checks the dock in the last 15 seconds of the 600-second physical idle interval and holds a process-owned display-idle sleep assertion during the handoff.
It verifies both desktops are active before disconnecting the Dell; a merely online, sleeping display is not usable.
On physical return or loss of console certainty, the guard queues an immediate macOS lock without waiting for BetterDisplay and only sends it to your own active console.
Dock changes trigger a lock once detected, but BetterDisplay calls can delay dock sampling.
On normal return, the guard makes one attempt to restore the Dell only if it observes your console unlocked before a successful native immediate lock request and locked afterward.
If the lock flag is already positive at return, the guard still requests the native lock but leaves display recovery to supervision because the flag can reflect the saver grace period.
It verifies the Dell is usable before turning off `Headless` and that the Dell is the sole usable main display before clearing the obligation.
The daily profile retains native idle, display sleep, and password grace; a display-idle assertion does not prove that macOS suppresses the native saver or supports closed-lid operation without the Dell.
The guard cannot intercept every first frame or input and samples the hardware rather than intercepting every change.

**Supervised acceptance:** Keep a separate way to reach the Mac and someone present who can authenticate and restore displays.
Verify preflight cancellation, then test actual Dell standby, stable KVM devices, and a usable unlocked virtual desktop for more than 900 seconds (600 seconds idle plus 300 seconds native password grace).
Verify a physical return requires authentication before the restored Dell shows the session, including during the grace period, and check lid, power, dock, and interrupted-agent cases separately.
A failed check means this setup is not suitable for unattended use.

**Recovery:** `~/Library/Application Support/tamper-lock-pending` is a durable obligation, not a preference.
With the opt-in enabled, launchd retries an owed lock before Input Monitoring is checked, even if Aqua ownership is unknown or HID access is denied.
A restart never replays display writes; exceptional or interrupted display changes require supervised recovery, even if the CLI later becomes available.
After a confirmed lock, the marker blocks further handoffs without repeating the recovery lock; ordinary physical-idle locking still applies after a fresh interval.
Stop the agent and reboot under supervision to rule out delayed display changes, then independently confirm a genuine macOS lock before manually restoring the displays.
With a separate way to reach the Mac, make the usable Dell main before turning off `Headless` and verify the final locked layout has only the Dell as main.
Only then retire the marker and restart the agent or disable the opt-in.
Check `~/Library/Logs/tamper-lock.log` for the reason; `--once` and `--dry-run` do not engage the handoff or recovery path.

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
