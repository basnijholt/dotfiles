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
A return, hardware identity change (including removals), probe uncertainty, or failed handoff requests an immediate native lock.
If standby changes the KVM or DCP registry identities, the guard locks rather than treating the new identities as normal.
The guard cannot intercept every first frame or input, and hardware is sampled rather than continuously intercepted.

**Supervised acceptance:** Use the real dock, monitor, and KVM, have a separate way to reach the Mac, and keep someone present who can authenticate and restore displays.
First verify that physical activity during preflight leaves the Dell on and the virtual screen off.
Then leave all physical inputs alone for **more than 900 seconds** (600-second native idle plus 300-second password grace) while testing the automation GUI remotely: verify actual Dell standby, stable KVM devices, and a usable, unlocked sole virtual desktop even past the native deadline and grace.
A display-idle assertion is not proof that macOS suppresses its native screen saver or that closed-lid operation continues without the Dell.
Verify a key or mouse return requires authentication before the restored Dell shows the session; also test representative lid, AC, KVM and interrupted-agent cases separately.
After authentication confirm the Dell is main again with `Headless` off and the idle interval starts fresh.
A failed check means the feature is not suitable for unattended use on that setup.

**Recovery:** `~/Library/Application Support/tamper-lock-pending` is recovery intent, not a preference; do not delete it to dismiss an error.
A graceful agent stop cancels the handoff and requests an immediate lock if input protection was armed.
With the opt-in still enabled, a restart attempts recovery before checking Input Monitoring and requests an immediate lock if none was confirmed for the interrupted handoff.
If the Dell or BetterDisplay is unavailable after a confirmed lock, the agent keeps recovery intent but does not repeatedly relock you after you authenticate.
If Input Monitoring is available, the physical-idle guard continues to lock on input after 600 seconds of inactivity, but new handoffs remain disabled until recovery completes.
To resume recovery, redock or restore BetterDisplay access, then lock the console normally so the agent can request and verify a fresh immediate lock before making display changes.
Check `~/Library/Logs/tamper-lock.log` if it still cannot restore.
It will not reconnect the Dell without positive active-console lock confirmation or turn `Headless` off without a verified usable Dell.
It verifies the Dell is main before clearing recovery intent, explicitly selecting it if opening the lid left the built-in panel main.
If a handoff command might still be in flight, the guard keeps recovery intent and waits for the transition before attempting to reverse it.
Once the guard verifies a reboot since the command was journaled, it reconciles the actual locked display layout instead of waiting for the old command.
If manual recovery is necessary, stop the agent's retries, obtain and independently verify a real macOS lock (not a sleeping display or screen saver), then restore the Dell as main and verify it is usable before retiring `Headless`.
Leave the marker for the agent to reconcile on restart; disable the opt-in only after safe restoration, and authenticate normally rather than bypassing the lock.
If a pending command never applied and the marker cannot be reconciled, retire the stale marker only after a supervised reboot rules out in-flight commands and you have independently confirmed the locked Dell-main layout with `Headless` off.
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
