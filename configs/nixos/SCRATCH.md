# Offline MindRoom guest scratch cutover

Only `local.pcScratch.mindroom` is enabled on bare `pc`, for guest `/tmp` and `llm_requests`.
Leave `local.pcScratch.tmp` off and host `/tmp` unchanged; do not reboot the PC.

## Cut over offline

1. After checking ZFS health and space for copies, snapshots and archive growth (~4–6 GiB/day), provision or reuse `zroot/scratch/mindroom-runtime` with `mountpoint=legacy` under snapshot- and replication-excluded `zroot/scratch`.
   Mount at an empty staging path, verify root `0:0` mode `0700` and prepare guest-owned `tmp` (`0:0`, `1777`) and `llm_requests` (`basnijholt:users`, `0700`).
   Pre-copy logs to staging, verify bytes of stable files, then unmount.
2. Temporarily suspend PC and guest deployments and confirm neither is in flight.
   Verify `/var/lib/mindroom-scratch` is unmounted, not a symlink, and empty or absent.
   Persistently activate the bare `pc` configuration from [flake.nix](flake.nix) with `nixos-rebuild switch`, leaving comin enabled.
   Deploy both guest archive units before attaching disks, holding service and timer through the guest restart.
   On each system, verify `/run/current-system` and `/nix/var/nix/profiles/system` match the intended generation.
   Confirm `findmnt --mountpoint /var/lib/mindroom-scratch` shows ZFS source `zroot/scratch/mindroom-runtime` and check ownership, modes and space.
   Abort on a missing or wrong mount; never create fallback sources.
3. Quiesce writers, take an independent private snapshot of guest logs, `/tmp` data and any archives, and verify a byte-identical test restore before changing guest paths.
   Record and disable guest autostart, then stop MindRoom.
   Reconcile quiesced logs on the verified, already-mounted host scratch using `rsync -aHAX --numeric-ids` from a guest-ID or verified idmapped view, never onto an active path.
   Compare file sets and bytes for active and finalized logs, retaining stale or conflicting copies separately.
   Verify ACLs, modes and guest IDs, then park originals privately and leave empty guest targets without stale sockets or locks.
4. With MindRoom stopped, add the required shifted disks and leave `worktrees` alone.

   ```bash
   incus config device add mindroom scratch-tmp disk source=/var/lib/mindroom-scratch/tmp path=/tmp shift=true required=true
   incus config device add mindroom scratch-llm-requests disk source=/var/lib/mindroom-scratch/llm_requests path=/home/basnijholt/.mindroom-chat/mindroom_data/logs/llm_requests shift=true required=true
   ```

   Start MindRoom with writers and archive units still held, and verify exact guest mounts, sticky `/tmp`, log privacy, service-user access and unchanged sibling paths.
   Only then resume chat writers, check health and new appends, and restore guest autostart.

## Seed and verify backups

With the timer held, lift the service hold and seed only immutable finals via `systemctl start mindroom-request-archive.service`.
Check `journalctl -u mindroom-request-archive` for errors, verify archive modes below, and compare finalized bytes through original paths to protected copies where available.
On conflict, the job leaves the scratch copy intact; keep both and investigate.
After a verified seed, lift the timer hold and explicitly run `systemctl start mindroom-request-archive.timer`.
Verify normal rollover and byte-check the resulting archive after the timer runs.

The persistent 00:45 local timer catches up late finals, but is not ordered with the NAS pull at 01:15 plus jitter.
Active logs and finals not yet archived and pulled are still vulnerable to PC disk failure.
Verify the seed from a NAS restore of PC `zroot/var` (Incus dir pool), without scratch.
Use only finalized archive names; ignore hidden rsync temp files from interrupted runs.
Verify the guest scratch dataset does not appear in new snapshots or replicas.
Release deployment holds only once desired deployments match the verified running and persistent profiles.

## Rollback or restore

Hold deployments temporarily, quiesce writers and archiving, and stop the guest.
Verify protected backups of scratch data and archives before changing paths or devices.
Remove only the added disks and restore ordinary guest paths before starting the guest.
Persistently switch the PC to the gate-off configuration without rebooting and repeat the profile and deployment checks before releasing holds.

A restored rootfs can contain device definitions but not external scratch.
Before recovery/startup, either recreate the verified mounts and required sources (with the original ownership and modes), or omit those devices and restore into ordinary guest paths.
Keep `local.pcScratch.mindroom` off if the host scratch dataset is absent.
Restore unique logs from the protected copies.
Before adopting restored archives, verify guest owner `basnijholt:users`, mode `0700` on `/var/lib/mindroom-request-archives`, and mode `0600` on its regular archives.
Recreate links by basename to `/var/lib/mindroom-request-archives/<basename>` (guest-absolute).
With the disks enabled, write links into the external `/var/lib/mindroom-scratch/llm_requests` source on the PC, not the hidden guest mount target.
Without the disks, write links into the ordinary guest log leaf.
Never clobber an existing path; compare bytes and keep conflicts separately.
Verify readers and backups before resuming.
Keep all old copies and history.
