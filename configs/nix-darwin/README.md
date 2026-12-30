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

Nix-darwin runs [Tamper Lock](https://github.com/basnijholt/tamper-lock) directly from the non-flake source pinned in [`flake.nix`](flake.nix) and [`flake.lock`](flake.lock).
Update the source revision and its lock entry together, leaving `nixpkgs-physical-idle-python` unchanged so the Input Monitoring grant stays on the same executable.
Nix-darwin owns the LaunchAgent, so do not use the upstream installer on these hosts.
The M1 Air, M2 Pro and Mac Studio use the upstream defaults, and only the personal M5 opts in to Dell standby.
The work M5 Max and Marcella's Air do not run the guard.
The Mac Studio has no lid or battery, so it only monitors physical input and hardware changes.

The guard is reactive, not a security boundary: the first input or frame can get through, and polling can miss brief hardware changes.
Lock macOS normally when you need the session secured.
Without Input Monitoring or a working pointer tap, lid control still works but the guard does not hold off macOS auto-lock while open or docked.
After a FileVault reboot, someone must log in to the desktop before the guard starts.
See [upstream usage and recovery](https://github.com/basnijholt/tamper-lock/blob/main/docs/usage.md) for lid and display behavior.

Warnings go to `~/Library/Logs/tamper-lock.log`.
If Input Monitoring is missing, grant it to the exact Nix Python executable named in the log.
Open the lid before a planned restart if applicable, then run `launchctl kill SIGTERM "gui/$(id -u)/org.nixos.tamper-lock"` from the logged-in account to let the guard clean up before launchd restarts it.
If a screen stays dark, use the brightness-up key for the built-in panel or the Dell's own controls for the external panel.

### Charging wake on personal MacBooks

After a long outage with the lid closed and no external display, the guard's AC-only sleep assertion helps the Mac stay awake if macOS wakes it when power returns.
The guard still requests a lock before allowing sleep when the battery grace period expires, and it does not wake a sleeping Mac itself.
On a short outage, reconnecting before grace expires cancels the guard's battery timeout, but Apple's charging `DisplayWake` can cause a native lock independently.
The M1 Air, M2 Pro and personal M5 opt in to `local.tamperLock.suppressChargingDisplayWake` to avoid that charging wake.
This undocumented PowerChime preference affects the whole account, not just closed-lid operation, and can also suppress the charging sound.

On Comin-managed Macs, capture the baseline before the signed change lands on `main`, because Comin deploys it automatically.
Run both exports as the primary user before activation to establish whether manual rollback is safe, then rerun them afterward to verify the result:

```sh
/usr/bin/defaults export com.apple.PowerChime -
/usr/bin/defaults -currentHost export com.apple.PowerChime -
```

Activation writes only the user `ChimeOnNoHardware` key as Boolean true when neither that key nor `ChimeOnAllHardware` exists in either scope.
A successful install reads the key back as `<true/>`, and an existing user Boolean true with no conflicting keys needs no write.
Other existing values or unreadable preferences are left alone with a warning.
Avoid editing these preferences during activation because the two scope checks and the write are not atomic.
After verifying activation, wait for a normal login or use Activity Monitor's ordinary Quit (not Force Quit) on PowerChime so its next launch reads the preference before you rely on it.

Test with the lid closed and no external display: on a short outage, reconnect before the two-minute grace expires and check that charging does not trigger a lock.
Separately, let a long outage run until the Mac locks and sleeps, then check that it stays reachable after waking on AC without unlocking the session.

For rollback, deploy the configuration with the option disabled before deleting the key manually, so activation cannot reinstall it.
Only if you confirmed both keys were absent in both scopes before installation, the key is still owned by this change, and the current user value is still Boolean true, run `/usr/bin/defaults delete com.apple.PowerChime ChimeOnNoHardware` as the primary user.
If ownership or the earlier state is uncertain, leave it alone.
After deleting the key, let PowerChime pick up the rollback on its next normal launch.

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
   Then [restart the guard gracefully](#lid-guard-m1-air-m2-pro-personal-m5-and-mac-studio).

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
