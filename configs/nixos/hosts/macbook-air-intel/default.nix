{ ... }:
{
  imports = [ ./apple-t2.nix ];

  networking.hostName = "macbook-air-intel";
  networking.nftables.enable = true;
  networking.firewall.enable = true;

  # Use compressed RAM for swap in the headless base and every desktop.
  zramSwap = {
    enable = true;
    memoryPercent = 50;
  };

  # Keep live swap on rebuilds without shadowing zram-generator's unit.
  systemd.units."systemd-zram-setup@zram0.service" = {
    overrideStrategy = "asDropin";
    text = ''
      [Service]
      X-RestartIfChanged=false
      X-StopIfChanged=false
    '';
  };

  # Deep sleep breaks the T2 USB controller on resume. Keep manual power
  # actions available, but lock instead of suspending on lid close.
  services.logind.settings.Login = {
    HandleLidSwitch = "lock";
    HandleLidSwitchExternalPower = "lock";
    HandleLidSwitchDocked = "ignore";
    IdleAction = "ignore";
  };

  # The default boot stays headless.
  specialisation.cosmic.configuration = import ./cosmic.nix;
  specialisation.plasma.configuration = import ./plasma.nix;

  # This host's first Home Manager activation clones dotfiles over HTTPS.
  systemd.services.home-manager-basnijholt = {
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];
  };
}
