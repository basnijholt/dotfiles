{
  systemd.tmpfiles.rules = [
    "d /var/lib/strata 0750 basnijholt users - -"
    "d /var/lib/strata/models 0750 basnijholt users - -"
    "d /var/lib/strata/models/qwen4-35b-a3b 0750 basnijholt users - -"
    "d /var/lib/strata/models/qwen4-35b-a3b-uncensored 0750 basnijholt users - -"
  ];

  systemd.services.llama-swap.serviceConfig = {
    # Let llama-swap stop its model processes before systemd reaps leftovers.
    KillMode = "mixed";

    # Models are disposable caches that llama-swap reloads on demand. Kill them
    # first under earlyoom or kernel OOM: user units at adj 200 otherwise
    # outrank even a 30 GiB Strata process at adj 0.
    OOMScoreAdjust = 1000;
  };
}
