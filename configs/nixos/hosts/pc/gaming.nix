# Gaming configuration (Bluetooth, Xbox controllers, Steam)
{
  # --- Bluetooth ---
  services.blueman.enable = true;

  hardware.bluetooth = {
    enable = true;
    powerOnBoot = true; # Automatically powers on Bluetooth after booting.
    settings.General = {
      experimental = true; # Show battery levels
      # Helps controllers reconnect more reliably.
      JustWorksRepairing = "always";
      FastConnectable = true;
    };
  };

  # --- Xbox Controller Support ---
  # Advanced driver for modern Xbox wireless controllers
  hardware.xpadneo.enable = true;
  # Disable ERTM to fix Bluetooth controller lag/disconnects
  boot.extraModprobeConfig = ''
    options bluetooth disable_ertm=Y
  '';

  # --- Steam ---
  programs.steam.enable = true;

  # --- GameMode ---
  # Gives games launched through `gamemoderun` higher CPU scheduling priority
  # and asks the system to switch into a performance-oriented profile while
  # the game is active.
  programs.gamemode = {
    enable = true;
    enableRenice = true;
    settings.general = {
      renice = 10;
      ioprio = 0;
      softrealtime = "auto";
      desiredgov = "performance";
      inhibit_screensaver = 1;
    };
  };

  # --- Sunshine (Game Streaming) ---
  # Note: Had to change per https://discourse.nixos.org/t/give-user-cap-sys-admin-p-capabillity/62611/2
  # In Sunshine Steam App use `sudo -u myuser setsid steam steam://open/bigpicture` as Detached Command.
  # In Steam Settings: Interface -> enable "GPU accelerated..." but disable "hardware video decoding".
  services.sunshine = {
    enable = true;
    autoStart = true;
    capSysAdmin = true;
    openFirewall = true;
  };

  # KMS probing needs an awake display, but service startup must not unlock GNOME.
  systemd.user.services.sunshine.serviceConfig.ExecStartPre =
    "-/home/basnijholt/.config/hypr/scripts/sunshine-mode.sh wake";
}
