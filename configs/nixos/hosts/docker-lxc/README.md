# Incus LXC Container with NixOS and Docker

## Split Docker storage

- On a physical ZFS Docker host, import `../../optional/docker-storage.nix` and opt in with `services.dockerStorage = { enable = true; runtime = "zroot/scratch/docker"; volumes = "zroot/var/docker-volumes"; };`.
- Use `mountpoint=legacy` for both physical datasets, keep scratch out of snapshots and mirrors, and verify that volumes are backed up (on HP, disable snapshots and pruning for `zroot/scratch` recursively; the NAS already mirrors `zroot/var`).
- Only migrate an existing rootful classic `overlay2` store without the containerd image store or daemon-wide `userns-remap`.
- Verify pool health, capacity, offline backups and logical database dumps, and record volume, anonymous binding, image and network inventories privately.
- Enable `local.nasDockerStorageSplit` on the NAS before provisioning quota-limited `ssd/scratch/docker` and durable `ssd/docker/volumes`, and verify the Sanoid exclusion and both Syncoid targets.
- With the NAS flag enabled, keep the volumes mirror replicated during staging and rollback, and expect freshness alerts until the mirror exists and is current.
- Disable comin and both Incus autostart flags for maintenance, quiesce writers, and stop `docker-prune.timer` and `docker-prune.service` before `docker.service` and `docker.socket` because pruning requires Docker.
- Before stopping the guest, use `nixos-rebuild boot` to stage the intended maintenance generation with both Docker units disabled at boot and `virtualisation.docker.autoPrune.enable = false`.
- After any maintenance NAS boot, wait for `nas-apply-incus-config` and turn both Incus autostart flags off again before continuing.
- Copy the complete volumes tree including `metadata.db` and the runtime tree excluding `volumes/` with `rsync -aHAXS --numeric-ids` from the offline filesystem in guest IDs where applicable, preserve dataset ACLs and encryption, and park the old tree intact.
- While the Incus guest is stopped, add two required, unshifted, nonrecursive disks from `/mnt/ssd/scratch/docker` and `/mnt/ssd/docker/volumes` to `/var/lib/docker` and `/var/lib/docker/volumes`, leaving the guest root, data, stacks and tank mounts unchanged.
- Prepare the tank mirror mountpoint, verify the volume snapshot on both mirrors and the exact read-only tank mount before manually starting the guest and Docker, then verify Docker mounts, volumes, applications and encrypted B2 sync; snapshots are per dataset, not pool-atomic.
- Restore-test guest, data, stacks and volumes from ZFS, recreating scratch, images, networks and anonymous bindings as needed; B2 is a secondary file backup, not a POSIX or database-consistent restore.
- To roll back, preserve new durable writes, stage a guest generation with the split disabled while it is still running with Docker stopped, then stop it, remove only the two added devices and restore the verified unsplit tree while leaving NAS scratch exclusions enabled.
- Restore normal Docker and Incus autostart and Docker auto-prune after verification, and resume comin only when its signed deployment configuration matches the chosen layout.

## Original setup

This runs as an Incus container on `nas`. It was created when `nas` still ran TrueNAS SCALE, so the steps below are from then.

1. I just created a basic NixOS LXC container via the UI on http://truenas.local/ui/containers/new.
2. Then NIC -> Add -> `br0`.

From a webUI shell, I then do (note I replaced the nix-cache.local with the IP because of DNS issues):
```bash
nixos-rebuild switch \
  --flake "github:basnijholt/dotfiles/main?dir=configs/nixos#docker-lxc" \
  --option sandbox false \
  --option substituters "http://192.168.1.145:5000 https://cache.nixos.org https://nix-community.cachix.org https://cache.nixos-cuda.org" \
  --option trusted-public-keys "build-vm-1:CQeZikX76TXVMm+EXHMIj26lmmLqfSxv8wxOkwqBb3g= cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY= nix-community.cachix.org-1:mB9FSh9qf2dCimDSUo8Zy7bkq5CX+/rkCWyvRCYg3Fs= cache.nixos-cuda.org:74DUi4Ye579gUqzH4ziL9IyiJBlDpMRn9MBN8oNan9M="
```

From TrueNAS shell, I then do:
```bash
# Required for Docker-in-LXC: nesting and privileged mode
incus config set docker security.nesting=true security.privileged=true

# Workaround for CVE-2025-52881: runc/AppArmor bug causes "open sysctl net.ipv4.ip_unprivileged_port_start: permission denied"
# See: https://github.com/opencontainers/runc/issues/4968
# This disables AppArmor for the container (acceptable for a Docker host container)
incus config set docker raw.lxc 'lxc.apparmor.profile=unconfined'

# Add required devices and mounts
incus config device add docker disk0 disk source=/mnt/ssd/docker/data path=/mnt/data recursive=true shift=true
incus config device add docker disk1 disk source=/mnt/ssd/docker/stacks path=/opt/stacks recursive=true shift=true
incus config device add docker disk2 disk source=/mnt/tank path=/mnt/tank recursive=true
incus config device add docker gpu gpu pci=0000:00:02.0

# Workaround for TrueNAS middleware bug: KeyError 'gputype' when listing devices
# The middleware expects gputype field but incus doesn't set it by default for PCI passthrough
# See: https://github.com/truenas/middleware/pull/17862
incus config device set docker gpu gputype=physical

incus restart docker
```