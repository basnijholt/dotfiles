{ config, ... }:

let
  user = config.system.primaryUser;
  home = "/Users/${user}";
  log = "/opt/homebrew/var/log/vllm-metal.log";
in
{
  homebrew.taps = [
    {
      name = "vllm-project/vllm-metal";
      clone_target = "https://github.com/vllm-project/vllm-metal";
    }
  ];
  # Match the explicit formula trust used in homebrew.nix.
  homebrew.extraConfig = ''
    brew "vllm-project/vllm-metal/vllm-metal", trusted: true
  '';

  # The previous GUI LaunchAgent disappeared during login-session churn.
  launchd.daemons.vllm-metal.serviceConfig = {
    UserName = user;
    WorkingDirectory = home;
    EnvironmentVariables = {
      HOME = home;
      PATH = "/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin";
    };
    RunAtLoad = true;
    KeepAlive = true;
    ThrottleInterval = 15;
    StandardOutPath = log;
    StandardErrorPath = log;
    ProgramArguments = [
      "/opt/homebrew/bin/vllm"
      "serve"
      "mlx-community/gemma-4-e4b-it-4bit"
      "--revision"
      "475b9088d29754a3379866cf5aeb6b41acd313c2"
      "--host"
      "127.0.0.1"
      "--port"
      "8000"
      "--served-model-name"
      "gemma4-e4b"
      "--enable-auto-tool-choice"
      "--tool-call-parser"
      "gemma4"
      "--reasoning-parser"
      "gemma4"
      "--max-model-len"
      "8192"
      "--kv-cache-memory-bytes"
      "2147483648" # 2 GiB, separate from weights and workspace.
      "--max-num-seqs"
      "2"
      "--max-num-batched-tokens"
      "2048"
      "--limit-mm-per-prompt"
      ''{"image":1,"audio":1,"video":0}''
    ];
  };
}
