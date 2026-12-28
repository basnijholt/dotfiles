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
For away mode, use `basnijholt-macbook-pro-m5-headless` explicitly; the physical hostname remains `basnijholt-macbook-pro-m5`.
Preserve any local edits when reconciling the live checkout with a reviewed revision.
Before switching to the daily personal M5 profile, verify that the guard's exact Python path still matches the existing Input Monitoring grant.
The pinned upstream v0.15.0 source still reports v0.14.0 in `comin --version`.

System-domain activations (boot and Comin) defer the KeepingYouAwake preference because macOS denies access to its app container in that context.
To bootstrap the preference, run the switch manually from Terminal (Aqua) or SSH (Background).

Homebrew activation on every profile, including manual `nixswitch`, uses `brew bundle --no-upgrade` to install missing entries and skip routine upgrades, with auto-update and cleanup disabled.
New installs can still require dependency updates or interactive preparation.
Run Homebrew maintenance separately, and avoid Bundle cleanup because some installed tools are intentionally unmanaged.
Both personal M5 profiles declare Stats and Back to Bug alongside BetterDisplay.

Run `comin status`, check `sudo tail -n 100 /var/log/comin.log`, and query `curl -fsS http://127.0.0.1:4243/metrics`.
If you need to approve a generation on an installation still in manual mode, match the UUID listed as needing confirmation for deployment in `comin confirmation show` to the Builder's generation UUID in `comin status`, then review the corresponding commit and its Homebrew impact.
Immediately before running `comin confirmation accept`, recheck both outputs and stop if the UUID or commit has changed, because the command accepts whichever generation is pending when it runs.
The [self-reload patch](https://github.com/nlewo/comin/pull/231) lets activation continue when launchd reloads comin, and the local compatibility patch lets comin record the resumed result.
The [generation preemption backport](https://github.com/nlewo/comin/pull/271) keeps the newest generation in the store while it waits for evaluation.
After a self-reload, verify `/run/current-system` and the activation effects directly.

## Physical-idle lock on the daily M5

With no external display, the daily M5 stays awake on a charger or power bank with the lid closed, even overnight, without a virtual display.
Closing the lid then keeps an unlocked session available to agents and turns off the built-in backlight on the first check, even during video playback.
Disconnecting an external display with the lid closed can still put the Mac to sleep on the charger, because macOS then restores normal lid sleep itself.
Opening the lid locks immediately only if the last closed-lid check was on the charger and saw an unlocked session and no external display, then restores the backlight behind the lock screen.
Unplugging with the lid closed locks an unlocked session before restoring normal lid sleep, which lets the Mac sleep immediately.
Stopping or updating the guard while an undocked Mac is closed on the charger locks it and restores normal lid sleep, so it sleeps until the lid is opened; open the lid before merging a change to the guard.

With the lid open on AC and no external display, the guard holds off macOS auto-lock after five minutes without physical input and turns off the built-in backlight after ten minutes once a check confirms that no app reports a `Video Wake Lock`.
The open-lid hold ends on physical input or a session lock, or after more than ten seconds without confirming that the lid is open, AC is connected, and no external display is attached.
On AC with exactly one external display that answers DDC/CI and reports input `0x19` (the Dell's Thunderbolt input), the guard also holds off auto-lock after five minutes, with the lid open or closed.
At ten idle minutes, if no app reports a `Video Wake Lock`, the Dell enters standby without disconnecting its display or USB hub, and the built-in backlight turns off if the lid is open.
If the display does not qualify, macOS auto-lock remains in charge while docked.
After ten idle minutes, the guard requests the native macOS lock on the first physical input it observes, before restoring brightness.
Opening while docked, unplugging with the lid open, and connecting or disconnecting an external display, keyboard, mouse, or Thunderbolt dock can also trigger the lock after ten idle minutes.
The first observation of each device class establishes a baseline, so being already docked does not itself trigger a lock.
Brief hardware changes can be missed between polls, and the first input or frame can get through before the lock.
If the guard crashes, the brightness-up key brings the screen back, and its restart reapplies or clears the lid setting even if input monitoring no longer works.
Before putting the Dell in standby, the guard records that a wake is owed.
When the hold ends or the guard restarts, it requests a DDC/CI wake only if that marker exists and clears it after all attached DDC displays report that they are on.
If the session has not locked since the standby request, the guard locks it before that wake, including when standby fails or the guard stops, updates, or restarts, so agents lose control until someone unlocks it.
Wake retries pause when the display cable is disconnected and resume on reconnect, even if its registry ID changed.
On shutdown the guard exits without waiting for the wake worker, which can retry for up to twenty seconds.
Clicks, movement, scrolling, and gestures on the built-in trackpad count as physical input, read through a listen-only event tap because the trackpad reports nothing to the HID manager.
Pointer events that an agent or another program posts do not count, but a virtual pointing device can.
Unreadable physical devices, virtual keyboards, and remapped special keys that do not appear as ordinary physical input do not reset the idle timer.
If the event tap cannot open, the guard logs one warning and leaves lid sleep and auto-lock to macOS, while keyboard, external mouse, and hardware locking still work after the idle period.
If either the lid control or display hold fails, the other can still work.
If the HID manager cannot open, the guard logs one warning and the normal macOS auto-lock stays in effect.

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

The `virtual-display` helper provides a 2560 × 1440 desktop with 5120 × 2880 backing pixels at 60 Hz for the primary user's logged-in Aqua session.
It does not create a login session, change sleep settings, or set up Screen Sharing.
The launch agent keeps the job name `org.nixos.betterdisplay` when it switches from BetterDisplay to `serve <primary-user>`.
`serve` starts only with no online display or with one usable, awake, independent built-in main.
It refuses any existing external or virtual display.

From this directory, build the helper with `nix build --no-link --print-out-paths .#darwinConfigurations.<profile>.config.system.build.virtualDisplay`, using a profile from [`flake.nix`](flake.nix).
From Terminal in the primary user's active desktop, run `<store-path>/bin/virtual-display inspect` to list the online displays and their modes.
Read the listing even if the command exits nonzero, as it does when no verified `Nix 5K` is present.

Switch one Mac at a time, with the M1 before the M2.
Keep the Mac on AC with the lid open, a working built-in panel, and a separate way to reach and recover it.
Never stop either display provider or roll back with the lid closed.
Leave BetterDisplay installed but turn off its own automatic start and quit the app, since replacing its launch agent does not quit it.
Use `inspect` to confirm that only the awake, usable, independent built-in main remains before switching.
Comin automatically applies Bas-signed commits on `main`, so make the first switch by hand before merging the opt-in.
Until the opt-in is on `main`, another deployment could switch the agent back to BetterDisplay.
Before switching, wait until `comin status` shows no running deployment and run `comin suspend`.
After merging, keep the lid open, wait until `comin status` shows the merged commit, run `comin resume`, and check that `serve` still runs once Comin has deployed it.
If Comin restarted in the meantime and `comin resume` reports that it is not suspended, run `comin suspend` and then `comin resume`.
In your local checkout, set `local.virtualDisplay.enable = true;` in the selected host's `extraModules` in [`flake.nix`](flake.nix) and run `sudo darwin-rebuild switch --flake .#<profile>` from this directory.
On the personal M5, select the headless profile explicitly with `sudo darwin-rebuild switch --flake ~/dotfiles/configs/nix-darwin#basnijholt-macbook-pro-m5-headless`.
`nixswitch` still selects the daily profile on that Mac.

Check that the `serve` owner and its `inspect --watch` child are both running, then use `log show --last 10m --process virtual-display` to check their current reports by PID.
With the lid open, look for `serve: verified built-in pair` from the current verifier with no later degradation, and use a fresh `inspect` to confirm both desktops and the Nix 5K mode.
Close the lid for the first time only after verifying the display pair and confirming that local and remote control both work with the lid open.
Supervise that lid close and reopen, and check for `serve: verified sole native main` while the lid is closed.
A verified layout does not prove remote control works when Nix 5K is the only screen.
Under supervision, confirm that login and remote control work with the lid closed and again after reopening it before relying on the Mac remotely.
The owner keeps an acquired display through setup or layout failure, sleep, lost console, or a lost verifier, but verifier loss ends layout reporting until restart.

A handled `SIGTERM` or `SIGINT` stops `serve` without a launchd retry.
To stop `serve`, run `launchctl kill SIGTERM "gui/$(id -u)/org.nixos.betterdisplay"` in Terminal as the logged-in primary user.
Launchd retries a failed start, but that does not guarantee a screen because every start must pass the Aqua console and display admission checks again.
The 30-second throttle delays retries; it is not a recovery deadline.
A rebuild that restarts the agent, a logout, or loss of the owner removes the native display.
Open the lid on each affected Mac before merging any change that rebuilds the helper, including a `flake.lock` update, because Comin can restart the agent and remove the display.
Test owner loss, retry, and rollback only with the lid open, a working built-in panel, and separate recovery access.
With those safeguards in place, roll back by stopping the native owner and switching back to a known-good generation.
Restore BetterDisplay's original startup only after the native job is no longer active or due to restart.
The helper does not restore macOS display layouts or guarantee recovery.
It does not lock the session or give privacy, so reopening the lid may show an unlocked desktop.
Do not use it for daily panel standby or to disconnect the last physical output.
The private macOS APIs can change, and synthetic checks cannot prove that closed-lid operation, Screen Sharing, or recovery will work on the actual setup.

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
