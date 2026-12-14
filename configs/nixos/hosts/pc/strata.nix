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

    # If kernel OOM kills a model, keep the proxy and embedding model up; llama-swap reloads on demand.
    OOMPolicy = "continue";
  };
}
