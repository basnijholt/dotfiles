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

For the first switch, follow the [Comin bootstrap instructions](#comin-all-macs) and name this Mac's entry in `darwinConfigurations` in [`flake.nix`](flake.nix) explicitly, because the current hostname won't match yet.
Activation sets HostName, LocalHostName, and ComputerName to that name.

After that, `darwin-rebuild` finds the configuration by LocalHostName, so in a new terminal use the alias:

```bash
nixswitch
```

## Comin (all Macs)

Comin automatically applies Bas-signed commits on `main` on all six profiles.
Before enabling automatic deployment, verify that the current remote `main` tip is signed by Bas and already contains the install-only Homebrew policy.
Comin builds the selected remote tip, not the bootstrap revision, so an older signed tip can still deploy a generation with `--force-cleanup --zap` after a newer local switch.
Do not use a local pre-merge branch or accept a pending manual confirmation to enable automatic mode.

For the first switch or the one-time transition from manual mode, confirm the remote tip still matches the reviewed commit, then use its exact SHA and the correct flake profile:

```bash
sudo darwin-rebuild switch --flake 'github:basnijholt/dotfiles/<reviewed-main-tip-sha>?dir=configs/nix-darwin#<profile>'
```

If `darwin-rebuild` is not installed yet, use `sudo nix run nix-darwin -- switch --flake` with the same flake reference.
The bootstrap switch itself bypasses Comin's signature verification.
Preserve any local edits when reconciling the live checkout with a reviewed revision.
Before switching to the daily personal M5 profile, verify that the guard's exact Python path still matches the existing Input Monitoring grant.
The pinned upstream v0.15.0 source still reports v0.14.0 in `comin --version`.

System-domain activations (boot and Comin) defer the KeepingYouAwake preference because macOS denies access to its app container in that context.
To bootstrap the preference, run the switch manually from Terminal (Aqua) or SSH (Background).

Homebrew activation on every profile, including manual `nixswitch`, uses `brew bundle --no-upgrade` to install missing entries and skip routine upgrades, with auto-update and cleanup disabled.
New installs can still require dependency updates or interactive preparation.
Run Homebrew maintenance separately, and avoid Bundle cleanup because some installed tools are intentionally unmanaged.
The personal M5 declares Stats and Back to Bug.

Run `comin status`, check `sudo tail -n 100 /var/log/comin.log`, and query `curl -fsS http://127.0.0.1:4243/metrics`.
If you need to approve a generation on an installation still in manual mode, match the UUID listed as needing confirmation for deployment in `comin confirmation show` to the Builder's generation UUID in `comin status`, then review the corresponding commit and its Homebrew impact.
Immediately before running `comin confirmation accept`, recheck both outputs and stop if the UUID or commit has changed, because the command accepts whichever generation is pending when it runs.
The [self-reload patch](https://github.com/nlewo/comin/pull/231) lets activation continue when launchd reloads comin, and the local compatibility patch lets comin record the resumed result.
The [generation preemption backport](https://github.com/nlewo/comin/pull/271) keeps the newest generation in the store while it waits for evaluation.
After a self-reload, verify `/run/current-system` and the activation effects directly.

## Lid guard (M1 Air, M2 Pro, personal M5 and Mac Studio)

When the Mac is plugged in with the lid closed and no external display, the guard keeps it awake and turns off the backlight, even if the session is locked.
If power drops, the guard keeps the Mac awake and dark for two minutes before allowing lid sleep; reconnecting the charger cancels the countdown.
At two minutes it locks if needed and lets the Mac sleep, and opening the lid during the countdown or on AC locks right away if the session was left unlocked.
A closed Mac that loses power while still docked locks and can sleep immediately.
Disconnecting an external display with the lid closed can still put the Mac to sleep on the charger because macOS restores normal lid sleep itself.
Stopping the guard on AC leaves the lid setting alone, but stopping on battery locks a closed session if needed and lets it sleep even during the two-minute wait.
The M1 and M2 still stay on with the lid open on AC, with display sleep and the screensaver disabled.

With Input Monitoring, the guard can delay macOS auto-lock after five idle minutes and darken the built-in panel at ten minutes if there is no video playback wake lock.
On AC it can do the same with a supported Dell display on Thunderbolt input `0x19`, putting that display in standby without disconnecting it.
After ten idle minutes physical input or a hardware change requests a lock, and the guard locks before waking a dark Dell unless the session has already locked.
Connecting or disconnecting a Bluetooth keyboard or mouse does not count, but using it does.
The first input or frame can get through, and polling can miss brief hardware changes.
Without Input Monitoring or a working pointer tap, lid control still works without holding off macOS auto-lock while open or docked.
After a reboot, someone must open the lid and log in locally because of FileVault.
The Mac Studio has no lid or battery, so there the guard only locks on physical input after ten idle minutes and on hardware changes.
If the guard is down, the brightness-up key restores a dark screen.

Warnings go to `~/Library/Logs/tamper-lock.log`.
If the personal M5 loses Input Monitoring, grant it to the exact Nix Python executable named in the log and restart the LaunchAgent.
The `nixpkgs-physical-idle-python` input keeps that executable stable across normal nixpkgs updates.

## Dedicated headless Homebrew setup

The M1, M2 and Mac Studio share a lean Homebrew cask list in [`headless-dev.nix`](headless-dev.nix).
The M2 also declares the MindRoom Chat cask.
The Mac Studio also imports the full [`homebrew.nix`](homebrew.nix) list.

## Headless Mac Studio

No monitor is needed: a network KVM on HDMI and USB covers the screen, keyboard and mouse.

1. Through the KVM, finish Setup Assistant with the account name `basnijholt` and turn on Remote Login in System Settings > General > Sharing.
2. Over SSH, install Homebrew and Nix as above, then do the first switch with the `basnijholt-mac-studio` profile.
   Follow [Installation for me](../../README.md#installation-for-me-basnijholt) for the shell setup, uv tools and AI CLIs, and install Xcode from the App Store.
3. Through the KVM, sign in to Tailscale, turn on Screen Sharing, and grant Input Monitoring to the Python executable named in `~/Library/Logs/tamper-lock.log`.
   Then restart the guard with `launchctl kickstart -k gui/$(id -u)/org.nixos.tamper-lock`.

With FileVault on, type the password on the KVM after a reboot, which also logs in and starts Tailscale.
Unlocking with `ssh` from the LAN works too, but it does not log in to the desktop, so Tailscale stays down until someone logs in through the KVM or Screen Sharing.

The profile makes the Mac start up whenever power is connected (macOS 26.5+), so it can be turned on remotely with a smart plug after a shutdown.
Before relying on it, check that `pmset -g | grep autorestartatconnect` prints 1.
Wait at least 30 seconds between cutting and restoring power.

## M2 iMessage bridge

The always-on M2 imports imessage.nix to install a pinned official bridge and run it as a user LaunchAgent.
Its database and config.yaml live in ~/Library/Application Support/mautrix-imessage/, outside the Nix store.
Activation generates config.yaml from the pinned bridge's example-config.yaml, the settings in imessage.nix, and secrets/imessage-bridge-secrets.yaml.age, then installs it with mode 0600.
The bridge rewrites config.yaml on start, so activation compares parsed YAML and only replaces the file and restarts the bridge when a setting changed; edit imessage.nix, not config.yaml.
The secret is a YAML fragment with appservice.as_token and appservice.hs_token, which must match configs/nixos/hosts/hetzner-matrix/secrets/imessage-appservice-env.age, and bridge.login_shared_secret, which is as_token: plus the double-puppet as_token from doublepuppet-appservice-env.age.
Rotate or edit it with cd secrets && nix run github:ryantm/agenix -- -e imessage-bridge-secrets.yaml.age, then switch; activation decrypts it with the Mac's SSH host key, so a replacement Mac needs its host key added to secrets/secrets.nix and the file rekeyed with agenix -r.

Apply the Mac configuration with `sudo darwin-rebuild switch --flake ~/dotfiles/configs/nix-darwin#basnijholt-macbook-pro-m2` and apply the server configuration under configs/nixos/hosts/hetzner-matrix too.
Run this from a Git checkout so the flake can see shared files under `configs/nixos`.
Grant Full Disk Access to /Users/basnijholt/Library/Application Support/mautrix-imessage/mautrix-imessage in System Settings and allow Messages automation and Contacts access when prompted.
Messages must be signed in, and the Mac user must be logged in after a reboot.
Launchd retries failed starts; logs are launchagent.stdout.log and launchagent.stderr.log in the private directory.
The Mac connects outbound to wss://mindroom.chat/_matrix/client/unstable/fi.mau.as_sync, so no inbound port on the Mac is needed.
Once both services connect, message @imessagebot:mindroom.chat in Element with help.
