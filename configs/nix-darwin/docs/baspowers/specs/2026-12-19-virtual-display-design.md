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
Use the same packaged executable for a bounded extension trial that leaves the existing main display in place.

The native helper is opt-in per profile until each migration has passed its acceptance checks.
Opting in selects the native helper only for the primary user's login.
Keep BetterDisplay installed for rollback and for secondary logins, and start only one provider per login.
Leave other users, work machines, power policy, physical attachment detection and Input Monitoring unchanged.
A previous interrupted handoff requires supervised recovery before switching.

## Rollout gates

Test the Air first, then the dedicated Pro, then the personal laptop.
For each, verify continued access during an additive trial before testing a sole virtual desktop, remote interaction, login, process loss, recovery and rollback.
Do not remove the working desktop or alter login settings as part of a trial.

On the daily laptop, the goal is still to switch after 600 seconds of physical inactivity while preserving power and USB over the display cable.
Turning off the final physical output is unsafe if losing the virtual display can re-expose an unlocked session before the guard runs.
Neither polling for a crash nor restoring a saved layout on restart can enforce that ordering.
Do not ship that operation until independently enforced lock-before-return, actual standby, continuous charging and input devices, and a usable remote desktop beyond 900 seconds are demonstrated together.
