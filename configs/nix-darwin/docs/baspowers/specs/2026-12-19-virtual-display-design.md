# A single headless display for the personal Macs

## Scope

Replace the experimental BetterDisplay handoff with a small, foreground macOS helper owned by the logged-in user.
The dedicated headless Macs need a persistent 5K desktop for Screen Sharing and automation, not a display preferences app.
The personal laptop can use the same helper in its existing headless profile, but its daily profile must preserve the physical-idle guard and native lock settings.

## Design

An original Objective-C command holds one process-owned virtual display with stable identity, 2560 × 1440 points at 2× and 60 Hz.
A fresh process checks the actual display identity, active geometry, independence and desktop mode because the creating process can see stale mode information.
Use Apple frameworks directly, without importing third-party source, buying a license or modifying the real display configuration.
A private API failure must be visible and must not cause a tight restart loop.

Use the same packaged executable for a bounded, supervised extension trial with the lid open and the physical panel usable.
Require exactly one online display: the requested awake, usable, independent main, which must not be `Nix 5K`.
Refuse a second display before creation because WindowServer can move an existing extension before the verifier can object.
Throughout the trial, check the original main's ID, identity, built-in status, geometry, mode, refresh and awake independent usability.
Verify the extension only when the unchanged main and the disjoint owned display are the only online displays.
Release only the owned display and report success only when the unchanged original main is the sole display.
The helper verifies the recovered layout but does not restore it if macOS rearranges it.

The dedicated `hold` can start with zero online displays or just an awake, independent, usable built-in main.
Verification requires the exact owned non-built-in display and mode, alone as main or extended without overlap alongside just the built-in panel with either display as main.
Sleep can retain verification only for an already verified hold with an otherwise valid layout.
An invalid or conflicting snapshot still drops a verified hold, so a transient layout during a lid transition can cause a throttled launchd retry.

The native helper is opt-in per profile until each migration has passed its acceptance checks.
The primary user's `org.nixos.betterdisplay` login agent starts BetterDisplay by default or runs the native helper directly after opt-in.
The label and plist path stay the same so nix-darwin attempts to unload the old job before loading its replacement in the primary user's launchd domain.
Unloading BetterDisplay's one-shot job does not quit the app, and the profile does not perform a live migration.
Before switching or rolling back, manually stop the outgoing provider, prevent it from restarting, and confirm a separate recovery path and the awake built-in main as the only online display.
Keep BetterDisplay installed for rollback and leave existing personal login items untouched by the profile.
Leave other users, work machines, power policy, physical attachment detection and Input Monitoring unchanged.
A previous interrupted handoff requires supervised recovery before switching.

## Rollout gates

Test the Air first, then the dedicated Pro, then the personal laptop.
For each, verify continued access during the additive trial, then separately prove additive `hold` from the open lid under supervision with the physical panel still available.
After opt-in, verify login and remote interaction as the lid closes and reopens naturally, without timers or a manual zero-display gap.
Keep a separate access path and test owner loss, recovery and rollback only while the physical panel is available.
Synthetic checks do not prove WindowServer or Screen Sharing behavior, and the helper does not provide privacy or enforce session locking.
Do not remove the working desktop or alter login settings as part of a trial.

On the daily laptop, the goal is still to switch after 600 seconds of physical inactivity while preserving power and USB over the display cable.
Turning off the final physical output is unsafe if losing the virtual display can re-expose an unlocked session before the guard runs.
Neither polling for a crash nor restoring a saved layout on restart can enforce that ordering.
Do not ship that operation until independently enforced lock-before-return, actual standby, continuous charging and input devices, and a usable remote desktop beyond 900 seconds are demonstrated together.
