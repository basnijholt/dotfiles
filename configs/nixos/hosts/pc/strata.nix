{ lib, pkgs, ... }:

let
  stateDir = "/var/lib/strata";
  modelDir = "${stateDir}/models/qwen4-35b-a3b";
  trunk = "${modelDir}/trunk40.gguf";
  bin = "${pkgs.strata}/bin";
  serverConfig = {
    exe = "${bin}/strata-qwen4-gguf";
    cwd = modelDir;
    log = "${stateDir}/qwen4-35b-a3b.log";
    tokenizer = "${modelDir}/pack/tokenizer";
    model_name = "qwen4:35b-a3b-strata";
    strict_model = true;
    arch = "qwen4exp_q4_lite";
    backend = "cuda";
    host = "127.0.0.1";
    # The proxy keeps the incoming Host header. IP literals and localhost
    # already pass Strata's Host check; list the DNS names clients use.
    allowed_hosts = [
      "pc"
      "pc.local"
      "llama.local"
      "llama.lab.nijho.lt"
    ];
    gpu = [
      0
      1
    ];
    layer_split = "auto";
    drafting = "off"; # Use the Qwen4 MTP path, not generic DFlash discovery.
    qwen4_mtp = "${modelDir}/mtp-rt";
    qwen4_mtp_mode = "on";
    # The engine parser expects each option and its value as separate strings.
    args =
      lib.cli.toCommandLine
        (name: {
          option = "--${name}";
          sep = null;
          explicitBool = false;
        })
        {
          pack = "${modelDir}/pack";
          native = trunk;
          native-dense-gguf = trunk;
          ple-gguf = "${modelDir}/ple.gguf";
          ple-io = "mmap";
          expert-profile = "${modelDir}/expert-profile-40x256.bin";
          expert-cache = "auto";
          prefill = 4096;
          max-context = 262144;
          kv = "int8";
          vram-reserve-mib = 512;
          vision = true;
        };
    vision = {
      exe = "${bin}/strata-vision";
      mmproj = "${modelDir}/mmproj-BF16.gguf";
      model = trunk;
      # Keep the resident projector in RAM, not in either GPU's expert budget.
      gpu = false;
    };
  };
in
{
  systemd.tmpfiles.rules = [
    "d ${stateDir} 0750 basnijholt users - -"
    "d ${stateDir}/models 0750 basnijholt users - -"
    "d ${modelDir} 0750 basnijholt users - -"
  ];

  # Let llama-swap stop the model process tree before systemd reaps leftovers.
  systemd.services.llama-swap.serviceConfig.KillMode = "mixed";

  # ai.nix embeds this store path in the llama-swap YAML, so a JSON change
  # changes the YAML derivation and fires the service's reloadTriggers.
  environment.etc."strata/qwen4-35b-a3b.json".source = pkgs.writeText "strata-qwen4-35b-a3b.json" (
    builtins.toJSON serverConfig
  );
}
