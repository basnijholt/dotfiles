{ config, ... }:

let
  user = config.system.primaryUser;
  log = "/opt/homebrew/var/log/ollama.log";
in
{
  # Run outside the GUI login session so logout cannot unload Ollama.
  launchd.daemons.ollama.serviceConfig = {
    UserName = user;
    ProgramArguments = [
      "/opt/homebrew/opt/ollama/bin/ollama"
      "serve"
    ];
    EnvironmentVariables = {
      HOME = "/Users/${user}";
      OLLAMA_HOST = "127.0.0.1:11434";
      OLLAMA_FLASH_ATTENTION = "1";
      OLLAMA_KV_CACHE_TYPE = "q8_0";
    };
    WorkingDirectory = "/opt/homebrew/var";
    StandardOutPath = log;
    StandardErrorPath = log;
    RunAtLoad = true;
    KeepAlive = true;
  };
}
