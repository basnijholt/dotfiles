{ lib, pkgs, ... }:

let
  stateDir = "/var/lib/strata";
  modelDir = "${stateDir}/models/qwen4-35b-a3b";
  trunk = "${modelDir}/trunk40.gguf";
  bin = "${pkgs.strata}/bin";
in
{
  systemd.tmpfiles.rules = [
    "d ${stateDir} 0750 basnijholt users - -"
    "d ${stateDir}/models 0750 basnijholt users - -"
    "d ${modelDir} 0750 basnijholt users - -"
  ];

  environment.etc."strata/qwen4-35b-a3b.json".text = builtins.toJSON {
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
    # already pass Strata's Host check; only add our local DNS names.
    allowed_hosts = [
      "pc"
      "pc.local"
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
          spec = 2; # Replaced by the Qwen4 MTP flags at server startup.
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
}
