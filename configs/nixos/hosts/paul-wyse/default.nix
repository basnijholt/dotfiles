# Paul's Wyse 5070 - Gateway to home services via Tailscale
#
# A minimal thin client that provides access to home network services
# for devices on Paul's local network. His router points DNS at this
# machine, which resolves *.local to itself and proxies requests home.
#
# Network flow:
#   Device → DNS (*.local) → Wyse CoreDNS → Caddy → Tailscale → Home services
{ lib, ... }:

{
  imports = [
    ../../optional/power.nix # A short press of the power button did nothing but power it off, for days
    ./networking.nix
    ./coredns.nix
    ./caddy.nix
    ./jellyfin.nix
    ./librespeed.nix
  ];

  # --- Disable services not needed on a gateway ---
  services.fwupd.enable = lib.mkForce false;
  services.syncthing.enable = lib.mkForce false;
  # Deliberately NOT comin-managed: 4 GB box where nix eval risks OOM, at
  # someone else's house where a wedged deploy is hard to fix.
  services.comin.enable = lib.mkForce false;

  # --- Come back by itself ---
  # It kept going offline with nobody around to turn it back on. The TCO
  # watchdog isn't usable ("Invalid pltconfig, ensure IPC1 device is enabled
  # in BIOS"), so rely on the kernel's lockup detectors and reboot on panic
  # (the sysctl applies on switch; panic=10 also covers early boot).
  boot.kernelParams = [ "panic=10" ];
  boot.kernel.sysctl = {
    "kernel.panic" = 10;
    "kernel.softlockup_panic" = 1;
    "kernel.hardlockup_panic" = 1;
  };

  # --- Tailscale for secure tunnel to home network ---
  services.tailscale.enable = lib.mkForce true;

  # Diagnostics only. Root manages /home/sjef and the source-restricted SSH key
  # there separately, so this account cannot authorize additional logins.
  users.users.sjef = {
    isNormalUser = true;
    description = "Sjef diagnostics";
    createHome = false;
    extraGroups = [ "systemd-journal" ];
  };

  # --- Override DNS settings (not on home network) ---
  # Use local CoreDNS, fallback to public DNS
  networking.nameservers = lib.mkForce [ "127.0.0.1" "1.1.1.1" "8.8.8.8" ];
  services.resolved.enable = lib.mkForce false; # CoreDNS handles DNS

  # --- Limit build resources (thin client has limited RAM) ---
  nix.settings.max-jobs = 1;
  nix.settings.cores = 2;

  # Zram swap - compressed RAM swap for builds
  zramSwap = {
    enable = true;
    memoryPercent = 50;
  };

  # Remove local network cache (not reachable from Paul's network)
  nix.settings.substituters = lib.mkForce [
    "https://cache.nixos.org/"
    "https://nix-community.cachix.org"
  ];

  # Small disk (28.5 GiB eMMC pool): a month of old generations leaves too
  # little room for Jellyfin's 2 GiB startup free-space check.
  nix.gc.options = "--delete-older-than 7d";

  services.journald.settings.Journal.SystemMaxUse = "100M";

  # Avoid writing crash dumps to eMMC, even temporarily for stack traces.
  systemd.coredump.settings.Coredump = {
    Storage = "none";
    ProcessSizeMax = 0;
  };
}
