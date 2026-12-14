# iMessage must run in the logged-in user's GUI session on a Mac.
{ config, lib, pkgs, ... }:

let
  stateDir = "/Users/${config.system.primaryUser}/Library/Application Support/mautrix-imessage";
  bridgeArchive = pkgs.fetchurl {
    url = "https://mau.dev/mautrix/imessage/-/jobs/95972/artifacts/download";
    hash = "sha256-qpnnA8+dx261KaykJJ8opS6w/e2wVbNCbWz00lHYnT4=";
  };
  bridgePackage = pkgs.runCommand "mautrix-imessage-300ba6d0-arm64"
    {
      nativeBuildInputs = [ pkgs.unzip pkgs.cctools ];
      # Preserve the upstream ad-hoc signature for macOS privacy permissions.
      dontFixup = true;
    } ''
    unzip ${bridgeArchive} -d bridge
    mkdir -p "$out/bin"
    # Use the signed ARM64 slice; the Intel slice is unsigned.
    lipo bridge/mautrix-imessage -thin arm64 -output bridge/mautrix-imessage-arm64
    install -m 0755 bridge/mautrix-imessage-arm64 "$out/bin/mautrix-imessage"
    install -m 0644 bridge/libolm.3.dylib "$out/bin/libolm.3.dylib"
  '';
  age = lib.getExe pkgs.age;
  yq = lib.getExe pkgs.yq-go;
  # Deep-merge YAML (JSON is YAML) files in order. Resetting node styles keeps
  # yq from turning nulls into '' when a merged map is flow style; strings that
  # need quotes stay quoted.
  mergeYaml = "${yq} eval-all --input-format yaml --output-format yaml '(. as $item ireduce ({}; . * $item)) | ... style=\"\"'";
  # Non-secret settings layered over the example config shipped with the pinned bridge.
  settings = {
    homeserver = {
      address = "https://mindroom.chat";
      websocket_proxy = "wss://mindroom.chat";
      domain = "mindroom.chat";
    };
    bridge = {
      user = "@basnijholt:mindroom.chat";
      personal_filtering_spaces = true;
      encryption = {
        allow = true;
        default = true;
        require = true;
        allow_key_sharing = true;
      };
    };
    logging.min_level = "info";
  };
  baseConfig = pkgs.runCommand "mautrix-imessage-config-base.yaml" { nativeBuildInputs = [ pkgs.unzip ]; } ''
    unzip -p ${bridgeArchive} example-config.yaml > example-config.yaml
    ${mergeYaml} example-config.yaml ${pkgs.writeText "settings.json" (builtins.toJSON settings)} > "$out"
  '';
  # YAML fragment with appservice.as_token, appservice.hs_token and bridge.login_shared_secret,
  # encrypted to the recipients in secrets/secrets.nix.
  secretsFile = ./secrets/imessage-bridge-secrets.yaml.age;
  user = lib.escapeShellArg config.system.primaryUser;
in
{
  # Keep the executable path stable for macOS privacy permissions.
  # Keep bridge setup after the shared post-activation steps.
  system.activationScripts.postActivation.text = lib.mkAfter ''
    /usr/bin/install -d -m 0700 -o ${lib.escapeShellArg config.system.primaryUser} -g staff ${lib.escapeShellArg stateDir}
    for name in libolm.3.dylib mautrix-imessage; do
      if ! /usr/bin/cmp -s "${bridgePackage}/bin/$name" "${stateDir}/$name"; then
        /usr/bin/install -m 0700 -o ${lib.escapeShellArg config.system.primaryUser} -g staff \
          "${bridgePackage}/bin/$name" "${stateDir}/.$name.new"
        /bin/mv -f "${stateDir}/.$name.new" "${stateDir}/$name"
      fi
    done

    # The bridge rewrites config.yaml on start, so compare parsed YAML and only
    # replace it, and restart the bridge, when the settings actually change.
    # Each step is checked on its own so a failed decryption can never install
    # a config without tokens.
    (
      umask 077
      cfg="${stateDir}/config.yaml"
      secrets=$(/usr/bin/mktemp "${stateDir}/.secrets.yaml.XXXXXX")
      tmp=$(/usr/bin/mktemp "${stateDir}/.config.yaml.XXXXXX")
      trap '/bin/rm -f "$secrets" "$tmp"' EXIT
      if ${age} --decrypt -i /etc/ssh/ssh_host_ed25519_key ${secretsFile} > "$secrets" \
        && ${yq} -e '[.appservice.as_token, .appservice.hs_token, .bridge.login_shared_secret] | all_c(tag == "!!str" and length > 0)' "$secrets" > /dev/null \
        && ${mergeYaml} ${baseConfig} "$secrets" > "$tmp"; then
        normalize() { ${yq} -o=json -I=0 'sort_keys(..)' "$1"; }
        if ! [ -f "$cfg" ] || [ "$(normalize "$tmp")" != "$(normalize "$cfg" 2>/dev/null)" ]; then
          /usr/sbin/chown ${user}:staff "$tmp"
          /bin/mv -f "$tmp" "$cfg"
          echo "mautrix-imessage: updated config.yaml, restarting the bridge" >&2
          uid=$(/usr/bin/id -u ${user})
          if /bin/launchctl print "gui/$uid/org.nixos.imessage" > /dev/null 2>&1; then
            /bin/launchctl kickstart -k "gui/$uid/org.nixos.imessage"
          fi
        fi
      else
        echo "mautrix-imessage: WARNING: could not render config.yaml, keeping the existing one" >&2
      fi
    )
  '';

  launchd.user.agents.imessage.serviceConfig = {
    ProgramArguments = [ "${stateDir}/mautrix-imessage" "--config" "${stateDir}/config.yaml" ];
    RunAtLoad = true;
    KeepAlive = true;
    ThrottleInterval = 30;
    WorkingDirectory = stateDir;
    Umask = 63; # 0077
    EnvironmentVariables.PATH = "/usr/bin:/bin:/usr/sbin:/sbin";
    StandardOutPath = "${stateDir}/launchagent.stdout.log";
    StandardErrorPath = "${stateDir}/launchagent.stderr.log";
  };
}
