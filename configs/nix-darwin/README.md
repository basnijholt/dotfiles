# Nix

On a fresh macOS machine, install [Homebrew](https://brew.sh/) first and put it on PATH for the current shell:

```bash
/bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
eval "$(/opt/homebrew/bin/brew shellenv)"
```

Then install [Determinate Nix](https://github.com/DeterminateSystems/nix-installer?tab=readme-ov-file#determinate-nix-installer) and open a new terminal:

```bash
curl -fsSL https://install.determinate.systems/nix | sh -s -- install
```

For the first switch, name this Mac's entry in `darwinConfigurations` in [`flake.nix`](flake.nix) explicitly, because the current hostname won't match yet.
Activation sets HostName, LocalHostName, and ComputerName to that name.

```bash
sudo nix run nix-darwin -- switch --flake ~/dotfiles/configs/nix-darwin#basnijholt-macbook-pro-m5
```

After that, `darwin-rebuild` finds the configuration by LocalHostName, so in a new terminal use the alias:

```bash
nixswitch
```

## M5 local inference

The personal M5 (normal and headless) runs `org.nixos.vllm-metal` as a system LaunchDaemon under the primary user. It binds only to loopback at port 8000. The Tailscale app owns its persistent Serve settings; on initial setup, or if those settings are reset, run on the M5:

```bash
/Applications/Tailscale.app/Contents/MacOS/Tailscale serve --bg --tcp 8000 tcp://127.0.0.1:8000
```

If migrating from the trial LaunchAgent, boot it out and move `~/Library/LaunchAgents/org.nixos.vllm-metal.plist` to Trash before switching generations, or both jobs will try to bind port 8000. The system job is `system/org.nixos.vllm-metal`. Verify `/health` and `/v1/models` over the tailnet after the switch. Move Ollama `/api/*` consumers to the OpenAI-compatible `/v1` API before switching: Homebrew cleanup will remove Ollama on this host.

## M2 iMessage bridge

The always-on M2 imports imessage.nix to install a pinned official bridge and run it as a user LaunchAgent.
Its database and config.yaml live in ~/Library/Application Support/mautrix-imessage/, outside the Nix store.
Activation generates config.yaml from the pinned bridge's example-config.yaml, the settings in imessage.nix, and secrets/imessage-bridge-secrets.yaml.age, then installs it with mode 0600.
The bridge rewrites config.yaml on start, so activation compares parsed YAML and only replaces the file and restarts the bridge when a setting changed; edit imessage.nix, not config.yaml.
The secret is a YAML fragment with appservice.as_token and appservice.hs_token, which must match configs/nixos/hosts/hetzner-matrix/secrets/imessage-appservice-env.age, and bridge.login_shared_secret, which is as_token: plus the double-puppet as_token from doublepuppet-appservice-env.age.
Rotate or edit it with cd secrets && nix run github:ryantm/agenix -- -e imessage-bridge-secrets.yaml.age, then switch; activation decrypts it with the Mac's SSH host key, so a replacement Mac needs its host key added to secrets/secrets.nix and the file rekeyed with agenix -r.

Apply the Mac configuration with `sudo darwin-rebuild switch --flake ~/dotfiles/configs/nix-darwin#basnijholt-macbook-pro-m2` and apply the server configuration under configs/nixos/hosts/hetzner-matrix too. Run this from a Git checkout so the flake can see shared files under `configs/nixos`.
Grant Full Disk Access to /Users/basnijholt/Library/Application Support/mautrix-imessage/mautrix-imessage in System Settings and allow Messages automation and Contacts access when prompted.
Messages must be signed in, and the Mac user must be logged in after a reboot.
Launchd retries failed starts; logs are launchagent.stdout.log and launchagent.stderr.log in the private directory.
The Mac connects outbound to wss://mindroom.chat/_matrix/client/unstable/fi.mau.as_sync, so no inbound port on the Mac is needed.
Once both services connect, message @imessagebot:mindroom.chat in Element with help.
