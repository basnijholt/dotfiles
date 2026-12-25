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

## Comin (all Macs)

Bootstrap from a reviewed Git checkout with `sudo darwin-rebuild switch --flake ~/dotfiles/configs/nix-darwin#<profile>`.
Without a working checkout, use the full SHA of a reviewed GitHub commit and the exact flake profile:

```bash
sudo darwin-rebuild switch --flake 'github:basnijholt/dotfiles/<reviewed-commit-sha>?dir=configs/nix-darwin#<profile>'
```

If `darwin-rebuild` is not installed yet, use `sudo nix run nix-darwin -- switch --flake` with the same flake reference.
The bootstrap switch bypasses Comin's signature verification, so review the revision and its activation effects before running it.
For away mode, use `basnijholt-macbook-pro-m5-headless` explicitly; the physical hostname remains `basnijholt-macbook-pro-m5`.
Before publishing the signed `main` update, manually switch the M2 from its local v0.14.0 bootstrap to this config so the unpatched daemon does not have to reload itself during activation.
The old target also lacks `services.comin.machineId`, which prevents comin from evaluating it.
The pinned upstream v0.15.0 source still reports v0.14.0 in `comin --version`.

System-domain activations (boot and Comin) defer the KeepingYouAwake preference because macOS denies access to its app container in that context.
To bootstrap the preference, run the switch manually from Terminal (Aqua) or SSH (Background).

Comin automatically applies Bas-signed commits on `main` on all six profiles.
Homebrew activation on every profile, including a manual `nixswitch`, installs missing entries without updating Homebrew, upgrading packages, or running cleanup.
Run Homebrew maintenance separately, and avoid Bundle cleanup because some installed tools are intentionally unmanaged.
Both personal M5 profiles declare Stats alongside BetterDisplay.

If the installed Comin is still in manual mode, use the bootstrap switch above once with a reviewed revision containing this policy and the exact profile to enable automatic deployment.
Do not approve an older generation to make that transition, because it could still run destructive Homebrew cleanup.
Preserve any local edits when reconciling the live checkout with a reviewed revision.
Before switching to the daily personal M5 profile, verify that the guard's exact Python path still matches the existing Input Monitoring grant.

Run `comin status`, check `sudo tail -n 100 /var/log/comin.log`, and query `curl -fsS http://127.0.0.1:4243/metrics`.
If you need to approve a generation on an installation still in manual mode, match the UUID listed as needing confirmation for deployment in `comin confirmation show` to the Builder's generation UUID in `comin status`, then review the corresponding commit and its Homebrew impact.
Immediately before running `comin confirmation accept`, recheck both outputs and stop if the UUID or commit has changed, because the command accepts whichever generation is pending when it runs.
The [self-reload patch](https://github.com/nlewo/comin/pull/231) lets activation continue when launchd reloads comin, and the local compatibility patch lets comin record the resumed result.
The [generation preemption backport](https://github.com/nlewo/comin/pull/271) keeps the newest generation in the store while it waits for evaluation.
After a self-reload, verify `/run/current-system` and the activation effects directly.

## Physical-idle lock on the daily M5

The daily M5 requests the native macOS lock on the first physical input it observes after ten idle minutes.
Once the session is unlocked and physically idle for ten minutes, the guard also polls for a lid opening, AC power disconnecting, or an external display, keyboard, mouse, or Thunderbolt dock connecting or disconnecting.
The first observation of each device class establishes a baseline, so being already docked does not itself trigger a lock.
Brief hardware changes between polls can be missed, and a frame or input can get through before the lock.
This best-effort lock is intended for docked use and supplements the normal macOS auto-lock.
Clicks, movement, scrolling, and gestures on the built-in trackpad count as physical input, read through a listen-only event tap because the trackpad reports nothing to the HID manager.
Pointer events that an agent or another program posts do not count, but a virtual pointing device can.
Unreadable physical devices, virtual keyboards, and remapped special keys that do not appear as ordinary physical input do not reset the idle timer.
If the event tap cannot open, the agent logs one warning and only keyboards and external mice count.
If the HID manager cannot open, the agent logs one warning and the normal macOS auto-lock stays in effect.

If the physical-idle lock is unavailable, check `~/Library/Logs/tamper-lock.log`.
If the warning mentions Input Monitoring, grant it to the exact Nix Python executable named in the log, not to Bash or another shell.
The grant applies to all scripts run by that interpreter, not just the guard.
Only the daily guard uses the `nixpkgs-physical-idle-python` input, so updates to the main `nixpkgs` input do not change its interpreter path.
When intentionally updating that pin, change both its URL revision and lock entry, then recheck that the exact executable in `ProgramArguments[0]` has Input Monitoring before deploying.
After fixing access, restart the LaunchAgent because it does not retry after a clean exit.

There is no automatic display handoff or physical disconnect on the daily M5.
If the virtual display owner crashes, neither crash polling nor restoring the layout on restart can guarantee that macOS locks before the last physical output returns.
The opt-in display helper does not change the daily guard or native macOS lock settings.

If you previously enabled the experimental `autoAway` handoff and it was interrupted, recover locally under supervision using a known-good earlier generation without the handoff before trying the native helper.
Ensure no old handoff commands can still run and independently confirm the session is genuinely locked before restoring outputs.
With a separate access path, restore the Dell as the usable main before turning off BetterDisplay's `Headless` display.
Only retire `~/Library/Application Support/tamper-lock-pending` after verifying the recovered layout and lock; the current guard does not read or clear that marker.

## Headless display (M1, M2 and personal M5 headless profile)

The native `virtual-display` helper holds an independent 2560 × 1440 desktop with a 5120 × 2880 backing mode at 60 Hz while the primary user's Aqua console is logged in.
It does not create a login session or change sleep, FileVault, Screen Sharing, Input Monitoring, or lock settings.
The always-on profiles retain their existing power settings, and Screen Sharing must already be available for remote desktop use.

Try it under supervision on the M1 first, then the M2, then the personal M5 with its headless profile, with a separate access path and local recovery available.
Build just the executable with `nix build --no-link --print-out-paths .#darwinConfigurations.<profile>.config.system.build.virtualDisplay` from this directory, using the exact flake profile name in [`flake.nix`](flake.nix).
Keep the Mac on AC with the lid open and the physical panel usable throughout the trial; do not use the trial to test closed-lid behavior.
From Terminal in the active Aqua console, run `<store-path>/bin/virtual-display inspect` and note the `main` display's numeric ID.
Read the display listing rather than relying on the exit status, since `inspect` exits nonzero when no verified `Nix 5K` is present.
The trial requires exactly one online display: the requested awake, usable, independent main, which must not be `Nix 5K`.
The helper refuses a second online display before creation because WindowServer can move an existing extension before the verifier can object.
Run `<store-path>/bin/virtual-display trial <main-id>` there to add a temporary extension without replacing the current main.
The trial releases only its own display after about 12 seconds, verifies that only the unchanged original main remains, and has a 20-second hard process deadline.
The verifier samples the main's ID, identity, built-in status, awake and independent usability, logical and backing dimensions, geometry, and refresh; it does not check continuously or compare mode IDs.
Keep the original desktop and login settings intact, and verify that local and remote control remain usable throughout the trial.
Stop the trial and use local recovery if the original desktop is disturbed.
The trial does not attempt to restore macOS layout changes, so confirm the original layout is usable again.
Do not migrate if the trial fails or disturbs the original desktop, even briefly.

For a longer supervised check alongside an existing desktop, run `<store-path>/bin/virtual-display stage <main-id>` in the foreground from the active Aqua console, using the same single-display check and numeric main ID as `trial`.
Keep the existing provider and all login settings intact, and start only with AC power, a separate access path, and known-good local recovery available.
`stage` owns only its new display and has no timed release, login agent, or automatic restart.
The fresh verifier reports an additive pair only when the unchanged original is still the usable main and the only other display is the verified, disjoint `Nix 5K`.
After proving a pair, it can report a verified sole native main if the original disappears; that is not pair proof or permission to migrate.
If the original returns, the verifier checks the full pair again rather than trusting the earlier result.
A degraded result, including mode setup failure after acquisition or loss of the verifier, does not release the new display, which might be the only usable output even during startup.
If the verifier exits, the owner keeps running but stops reporting verified layouts; recover under supervision rather than relying on an automatic retry.
Set a supervised test window, and independently check app behavior and remote control instead of treating a layout report as evidence that either works.
Before stopping with Ctrl-C or `SIGTERM`, independently re-establish and check the fallback desktop and recovery access.
Either stop signal exits immediately during private API setup, even if setup has stalled.
An abrupt owner exit or session loss can remove the native display immediately; the private API may change or fail, and there is no guarantee of privacy or automatic recovery.

For a supervised additive `hold` proof, leave the lid open, disable BetterDisplay's own automatic start, and quit it without uninstalling it.
Use `inspect` to confirm that only the awake, independent built-in main remains before starting the native owner.
From the active Aqua console, run `<store-path>/bin/virtual-display hold <primary-user>` in the foreground and verify the independent `Nix 5K` extension and Screen Sharing while the physical panel is still usable.
Stop the test owner and repeat that `inspect` check before changing the login profile.

Both providers use the same `org.nixos.betterdisplay` label and plist in the primary user's `~/Library/LaunchAgents`.
On replacement, nix-darwin attempts to unload that job in the primary user's launchd domain before loading the updated plist.
There is no automatic live migration or quit, and unloading BetterDisplay's one-shot launch agent does not stop the app.
For either startup path, first verify an independent access path and known-good local recovery with the lid open and the Mac on AC.
Stop any foreground `hold`, `trial`, or `stage` only after verifying that the existing desktop and recovery access work without it.
Leave BetterDisplay installed with its own automatic start disabled for the primary user.

- For the built-in path, manually quit BetterDisplay and use `inspect` to confirm that only the awake, independent, usable built-in main remains.
- For additive migration, leave BetterDisplay running and use `inspect` to confirm that its own virtual 5K is the only online display and is the usable main.
  Check in BetterDisplay that this is the virtual display you intend to keep, and check the listing for a non-built-in main with vendor/model `0896:ceed`, a nonzero serial, and `2560x1440 / 5120x2880 @ 60.00 Hz`.
  The UUID lookup requires a Swift toolchain, such as Xcode or the Xcode Command Line Tools.
  In the same Aqua console, run `swift -e 'import ApplicationServices; import Foundation; let id = CGMainDisplayID(); if let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() { print(id, CFUUIDCreateString(nil, uuid)!) }'` and confirm the numeric ID matches the inspected main.
  Copy the exact uppercase UUID printed there, not the numeric ID, and run `defaults write org.nixos.virtual-display MigrationDisplayUUID -string <uuid>` as the primary user without `sudo`.
  Keep the UUID and serial private and out of the configuration and shared logs.

Set `local.virtualDisplay.enable = true;` in the selected host's `extraModules` settings in [`flake.nix`](flake.nix), then use that profile for the next generation.
On the personal M5, select the headless profile explicitly with `sudo darwin-rebuild switch --flake ~/dotfiles/configs/nix-darwin#basnijholt-macbook-pro-m5-headless`.
`nixswitch` selects the daily profile because the LocalHostName stays `basnijholt-macbook-pro-m5`.
The managed login agent is installed only for the primary user, and the profile does not change anyone's own login items.
Without opt-in, the default BetterDisplay job is unchanged.
The agent runs `serve <primary-user>` and creates only on the intended Aqua console after successfully enumerating no online displays, one valid built-in main, or the sole pinned BetterDisplay main described above.
The pinned main must also be awake, independent, unmoved at `(0,0)`, and match the observed 5K mode and refresh; other external and virtual displays are refused.
Before accepting additive startup, identify the live `serve` owner and its live `inspect --watch` child, then review `log show --last 10m --process virtual-display` for both PIDs from this run.
Require the latest layout report for those processes to be the current verifier's exact `virtual-display: serve: verified additive pair; original still usable main`, with no later degradation from either process and no loss of the verifier.
Do not accept a pair report from an earlier run or one superseded by a later report.
While both processes are still live, independently run a fresh local `inspect` to confirm that the same original is still the usable main and the verified, independent `Nix 5K` is the only other online display.
Check that both the original desktop and Screen Sharing are usable before accepting startup.
After additive startup, remove only the pin with `defaults delete org.nixos.virtual-display MigrationDisplayUUID` as the primary user.
The pin permits addition only, and removing it does not affect an existing owner but does prevent a restart beside BetterDisplay.
An additive pair report is not permission to promote the native display, stop either provider, or change login settings, and the helper does none of those things.

With verified independent access and a usable fallback, supervise any manual migration and verify the resulting desktop before relying on it remotely.
The fresh verifier distinguishes the unchanged additive pair, a sole native main, a disjoint native and built-in pair with either display as main, and an unverified or degraded layout.
During lid transitions the built-in panel may be inactive or asleep, and a sleeping native display can retain but not establish verification of an otherwise valid native layout.
Let the lid close and reopen naturally without a timer or a manual zero-display gap, and verify login and remote control through both transitions under supervision.
The agent retains an acquired display on mode setup, console, layout, sleep, or verifier failure; loss of the verifier ends layout reporting until the owner is restarted.
A handled `SIGINT` or `SIGTERM` stops `serve` cleanly without a launchd retry; a failed start or crash triggers an unsuccessful-exit retry subject to the 30-second throttle.
A rebuild, user switch, logout, or abrupt owner exit can remove the native desktop immediately or interrupt a pending retry, and the retry may be blocked by the current layout or console.
Test owner loss, retry, and rollback only with the physical panel available, and independently verify a usable fallback desktop and separate recovery access before stopping or rolling back.
For supervised rollback, stop the native owner before returning to the known-good generation, then restore BetterDisplay's original start path only once the native job is no longer active or scheduled to restart.

The helper depends on private macOS display APIs that can change or disappear, and a synthetic mode check does not establish real WindowServer, Screen Sharing, closed-lid, or post-login behavior.
The helper does not provide privacy, enforce session locking, or guarantee authentication or recovery.
Do not rely on closing the lid or losing the virtual display to lock the session; reopening the lid may expose an unlocked session on the built-in panel.
Do not use this as a daily panel-standby feature or as a way to disconnect the last physical output.
Actual panel standby, continuous charging and USB input over the display cable, usable remote control beyond 900 seconds, authenticated return, and safe recovery after owner loss remain unproven for a daily handoff.
Any future handoff after 600 seconds of physical inactivity must demonstrate these together, with lock-before-return enforced independently of the display owner.

### Dedicated headless Homebrew setup

The M1 and M2 share a lean Homebrew cask list in [`headless-dev.nix`](headless-dev.nix).
BetterDisplay is managed manually on the M1; the M2 declares BetterDisplay and MindRoom Chat as casks.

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
