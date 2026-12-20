# Bas Nijholt's NixOS configs

## 3-Tier Module Architecture

```
configs/nixos/
├── common/           # Tier 1: shared by ALL hosts
├── optional/         # Tier 2: opt-in modules (desktop, audio, virtualization, power, etc.)
├── hosts/            # Tier 3: host-specific modules
├── installers/       # ISO builder
└── archive/          # Old migration scripts/notes
```

## Configurations

| Config | Type | Description |
|--------|------|-------------|
| `pc` | Physical | Desktop/workstation (NVIDIA, Hyprland, AI services) |
| `nuc` | Physical | Media box (Kodi, ZFS, desktop + power management) and primary LAN DNS (CoreDNS on `192.168.1.2`) |
| `hp` | Physical | Headless server (ZFS, virtualization + power management), secondary LAN DNS (CoreDNS on `192.168.1.3`), print server and UPS server |
| `nas` | Physical | Primary NAS: ZFS pools, fleet backup target, replication + watchdogs |
| `hp-incus` | Incus VM | HP config for Incus VM testing |
| `nuc-incus` | Incus VM | NUC config for Incus VM testing |
| `pc-incus` | Incus VM | PC config for Incus VM testing (GPU services build but won't run) |
| `pc-vmtest` | VM test | PC config for local `nixos-anywhere --vm-test` runs |
| `dev-vm` | Incus VM | Lightweight dev environment (x86_64) |
| `dev-lxc` | Incus LXC | Dev container on the NAS for coding agents and test runs |
| `mindroom` | Incus LXC | MindRoom lab/runtime container with local Matrix and web services |
| `docker-lxc` | Incus LXC | Docker-focused container (x86_64) |
| `nix-cache` | Incus LXC | Nix cache server with ncps (`:8501`) and Harmonia (`:5000`) |
| `hetzner-matrix` | Cloud VPS | Hetzner ARM Tuwunel Matrix homeserver for MindRoom |
| `hetzner-bootstrap` | Bootstrap | Minimal first-stage config for Hetzner ARM installs |
| `hetzner` | Cloud VPS | Minimal Docker Compose host for websites (Hetzner Cloud) |
| `hetzner-saas` | Cloud VPS | Hetzner x86_64 K3s control plane for MindRoom SaaS |
| `hetzner-saas-bootstrap` | Bootstrap | Minimal first-stage config for Hetzner SaaS installs |
| `hetzner-saas-worker-1` | Cloud VPS | Hetzner x86_64 K3s worker for MindRoom SaaS |
| `hetzner-saas-worker-1-bootstrap` | Bootstrap | Minimal first-stage config for the Hetzner SaaS worker |
| `sfu-us` | Cloud VPS | Vultr Seattle x86_64 LiveKit SFU for MindRoom |
| `sfu-us-bootstrap` | Bootstrap | Minimal first-stage config for Vultr `sfu-us` installs |
| `gce-dev` | Cloud VM | Google Compute Engine x86_64 dev box for coding agents |
| `paul-wyse` | Physical | Gateway to home services via Tailscale (Dell Wyse 5070) |
| `paul-wyse-incus` | Incus VM | Paul Wyse config for Incus VM testing |
| `pi4` | Physical | Raspberry Pi 4 - lightweight headless server with ZFS on SSD (aarch64) |
| `pi3` | Physical | Raspberry Pi 3 - lightweight headless server with WiFi (aarch64) |
| `pi3-bootstrap` | SD Image | Minimal Pi 3 bootstrap image with WiFi + SSH |
| `pi4-bootstrap` | SD Image | Minimal Pi 4 bootstrap image with WiFi + SSH |
| `installer` | ISO | Minimal installer with SSH enabled |
| `paul-wyse-installer` | ISO | Installer for Paul's Wyse 5070 with auto-install script |

## Quick Commands

```bash
# Build a system
nix build .#nixosConfigurations.hp.config.system.build.toplevel

# Build installer ISO
nix build .#nixosConfigurations.installer.config.system.build.isoImage
cp result/iso/*.iso /tmp/nixos.iso
```

## Install Cheatsheet

Boot from installer ISO, then:

```bash
# Partition and mount (replace #hp with #nuc for NUC)
nix --extra-experimental-features 'nix-command flakes' run github:nix-community/disko -- \
  --mode destroy,format,mount --yes-wipe-all-disks \
  --flake github:basnijholt/dotfiles/main?dir=configs/nixos#hp

# Install
nixos-install --root /mnt --no-root-passwd \
  --option substituters "http://192.168.1.145:8501 http://192.168.1.145:5000 https://cache.nixos.org https://nix-community.cachix.org https://cache.nixos-cuda.org" \
  --option trusted-public-keys "build-vm-1:CQeZikX76TXVMm+EXHMIj26lmmLqfSxv8wxOkwqBb3g= cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY= nix-community.cachix.org-1:mB9FSh9qf2dCimDSUo8Zy7bkq5CX+/rkCWyvRCYg3Fs= cache.nixos-cuda.org:74DUi4Ye579gUqzH4ziL9IyiJBlDpMRn9MBN8oNan9M=" \
  --flake github:basnijholt/dotfiles/main?dir=configs/nixos#hp
```

For Incus VM installation, see the instructions in:
- `hosts/hp/incus-overrides.nix` (HP VM)
- `hosts/nuc/incus-overrides.nix` (NUC VM)
- `hosts/pc/incus-overrides.nix` (PC VM)

> **Note:** Default password is `nixos`. Change it after first boot with `passwd basnijholt`.

## Hetzner Cloud Installation

```bash
echo 'HCLOUD_TOKEN="your-token"' > hosts/hetzner/.env  # Create API token at hetzner.cloud
./hosts/hetzner/deploy.py deploy                       # Deploys CAX11 ARM server (€3.29/mo)
```

After deployment, set your password: `ssh basnijholt@<IP>` then `passwd`.

## Nix Cache Server Setup (nix-cache)

See [hosts/nix-cache/README.md](./hosts/nix-cache/README.md) for instructions on setting up the cache server container with ncps and Harmonia.

## Paul's Wyse 5070 Gateway (paul-wyse)

See [hosts/paul-wyse/README.md](./hosts/paul-wyse/README.md) for installation and setup instructions.

## MindRoom guest scratch

The bare `pc` enables scratch for the MindRoom guest only; the host `/tmp` is unchanged.
See [SCRATCH.md](SCRATCH.md) for the offline guest cutover, archive verification, and recovery.

## Muse Glimmer Turbo on `pc`

Select `muse-glimmer:1.5-30b-turbo` explicitly in llama-swap for the text-only Docker backend on GPU 0; it swaps normally and unloads after the shared one-hour idle TTL.
Have the tested local image `local/glimmer-turbo:3e5dfe8-n4xrglrr` (ID `sha256:2ac8c63d7e70f8dd60d3fb17af660ac747f23d3c6a24e900811a721b76ba9450`) present in Docker with NVIDIA CDI device `nvidia.com/gpu=0` available; the launcher never pulls and weekly pruning excludes the image by its `turbo.sha` label.
Stage the readable target and draft GGUFs from the [pinned upstream `versions.env`](https://github.com/NevermindNilas/glimmer-turbo/blob/3e5dfe8808c09177b22c5d15e392531f2af3c576/versions.env) under `/home/basnijholt/.local/share/glimmer-turbo/models/` (not symlinks outside that mount).

## Primary NAS (nas)

See [hosts/nas/README.md](./hosts/nas/README.md) for the NAS ZFS/Incus architecture and [hosts/nas/CUTOVER.md](./hosts/nas/CUTOVER.md) for reinstall and recovery notes.
