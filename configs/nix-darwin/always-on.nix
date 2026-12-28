{ config, lib, ... }:
{
  # The shared AC-only override already keeps guarded Macs from idle-sleeping on AC.
  power.sleep.computer = lib.mkIf (!config.local.tamperLock.physicalIdle) "never";
  power.restartAfterFreeze = true;
  # Always on the charger, so keep the battery from sitting at 100%
  local.chargeLimit = 80;

  # Tailscale's GUI app only runs inside a login session, and its own
  # "Launch at login" setting can be off. Open it at login so the Mac comes
  # back on the tailnet after a reboot without anyone opening it by hand.
  launchd.user.agents.tailscale = {
    command = "/usr/bin/open -a Tailscale";
    serviceConfig.RunAtLoad = true;
  };
  # Opening the app doesn't connect if it was stopped before. AlwaysOn makes it
  # connect on launch and hides Disconnect. The Standalone app reads its
  # system policies from these user defaults as well as from MDM profiles.
  # The cask auto-updates, so brew bundle never upgrades it underneath AlwaysOn.
  system.defaults.CustomUserPreferences."io.tailscale.ipn.macsys"."AlwaysOn.Enabled" = true;

  # A macOS update restarts the Mac, and then Tailscale and the user agents
  # stay down until someone logs in (FileVault rules out auto-login). Install
  # macOS updates by hand instead.
  system.defaults.SoftwareUpdate.AutomaticallyInstallMacOSUpdates = false;

  system.activationScripts.postActivation.text = lib.mkIf (!config.local.tamperLock.physicalIdle) ''
    # power.sleep.computer only covers idle sleep; closing the lid still sleeps without this.
    # This is global, so on battery it also stays up and rides out short power cuts.
    pmset -a disablesleep 1
  '';

  # Not declarative: Screen Sharing has to be switched on once in System
  # Settings > General > Sharing. Starting it with launchctl opens port 5900,
  # but macOS then rejects clients with "Screen Sharing is not permitted".
}
