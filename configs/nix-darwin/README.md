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

`local.tamperLock.autoAway` is **off by default** and can only be set to `true` in the daily `basnijholt-macbook-pro-m5` profile in [`flake.nix`](flake.nix), not the headless profile.
Do not enable it unattended; activation and hardware acceptance need separate approval.
It needs the existing Input Monitoring grant for the versioned Nix Python, a closed lid on AC, and your own active and unlocked Aqua console.
Start with `DELL U4025QW` as the sole active, main display and an existing `Headless` virtual screen definition switched off and configured for an independent desktop, not mirroring.
BetterDisplay must already be running with CLI integration enabled and a compatible Pro license (CLI reads observed on 5.4.1).
Existing associations must allow independent connect/disconnect; the guard does not edit them or change any privacy or power preferences.
The daily profile keeps the native 600-second idle timer, 10-minute display sleep, and 300-second password grace.

In the last 15 seconds before the deadline the guard checks the dock and console and takes a process-owned display-idle sleep assertion, which it drops on cancellation, lock, or process exit.
At 600 seconds of observed physical HID inactivity it verifies a usable `Headless` desktop before disconnecting the Dell so it can go to standby.
A return, hardware identity change (including removals), probe uncertainty, or failed handoff requests an immediate native lock if your active console can be identified.
If standby changes the KVM or DCP registry identities, the guard locks rather than treating the new identities as normal.
The guard cannot intercept every first frame or input, and hardware is sampled rather than continuously intercepted.

**Supervised acceptance:** Use the real dock, monitor, and KVM, have a separate way to reach the Mac, and keep someone present who can authenticate and restore displays.
First verify that physical activity during preflight leaves the Dell on and the virtual screen off.
Then leave all physical inputs alone for **more than 900 seconds** (600-second native idle plus 300-second password grace) while testing the automation GUI remotely: verify actual Dell standby, stable KVM devices, and a usable, unlocked sole virtual desktop even past the native deadline and grace.
A display-idle assertion is not proof that macOS suppresses its native screen saver or that closed-lid operation continues without the Dell.
Verify a key or mouse return requires authentication before the restored Dell shows the session, including during the native password grace.
Test representative lid, AC, KVM and interrupted-agent cases separately.
After authentication confirm the Dell is main again with `Headless` off and the idle interval starts fresh.
A failed check means the feature is not suitable for unattended use on that setup.

**Recovery:** `~/Library/Application Support/tamper-lock-pending` records recovery intent, not a preference; do not delete it to dismiss an error.
Once the idle deadline is reached, a return or interruption requests an immediate native lock.
A restart with the opt-in enabled tries to recover before checking Input Monitoring.
A lock flag alone can reflect the native password grace, so recovery requires a native immediate lock request to return successfully on your active console and then a positive lock flag.
Those checks do not prove macOS presented a password challenge; verify authentication during supervised acceptance.
The guard verifies that the Dell is usable before turning off `Headless` and verifies the Dell is main before clearing display recovery intent.
A failed pre-handoff lock can leave a lock-only intent, which never authorizes display changes.
The guard keeps a lock obligation until those checks succeed, using launchd to retry if Input Monitoring is unavailable.
If the Dell or BetterDisplay is unavailable after a confirmed lock, authenticate normally; the intent blocks new handoffs without forcing another recovery lock.
The ordinary physical-idle lock still applies on return after a fresh 600-second interval.
Restore the dock or BetterDisplay and lock the console normally to retry, restarting the LaunchAgent while locked if it exited for lack of Input Monitoring.
On deferred recovery, the guard renews the immediate lock before a display write, not while waiting for an unavailable Dell or an authenticated user.
Check `~/Library/Logs/tamper-lock.log` for the reason if recovery is deferred.
If a BetterDisplay write may have been dispatched but its effect was not confirmed, the guard does not reverse or replay it and the log asks for supervised recovery.
For supervised recovery, stop the LaunchAgent and reboot under supervision to rule out delayed display changes.
Use a separate way to reach the Mac and independently confirm a genuine macOS lock (not a sleeping display or screen saver) before changing the displays.
Restore and verify the usable Dell as main before turning off `Headless`, then verify the final layout is still locked with the Dell main and `Headless` off.
Only after those checks may you retire the marker and restart the agent or disable the opt-in.
`--once` and `--dry-run` never engage the handoff or recovery path.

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
