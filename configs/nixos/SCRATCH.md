# Offline PC and MindRoom scratch cutover

The bare PC gates default off. Merging neither attaches disks nor moves data.
After provisioning, PC and MindRoom `/tmp` use separate on-disk ZFS scratch;
`llm_requests` is the only other guest path moved.

## Provision offline

1. Schedule a maintenance window. Stop writers and the MindRoom guest, record
   and disable guest autostart, and keep a console and a known-good boot entry.
   Preserve unique files from both old `/tmp` paths and the old log directory
   in independent, private storage and verify a restore. Do not carry over
   stale runtime sockets and locks. Check ZFS health and free space for the
   staged copies, retained originals, snapshots and archive growth (~4–6 GiB/day).
2. Suspend comin on the PC and check `comin status` for any in-flight deploy.
   Suspension does **not** survive reboot. Use `services.comin.enable =
   lib.mkForce false` in a local maintenance config. Install a rollback entry
   with the old gate values and comin disabled (`nixos-rebuild boot`, not `switch`).
3. Reuse `zroot/scratch`, already excluded from snapshots and replication.
   Create `zroot/scratch/pc-tmp` and `zroot/scratch/mindroom-runtime` with
   `zfs create -o mountpoint=legacy …`; leave `zroot/tmp` alone. Mount the
   datasets at empty staging paths, never a live `/tmp`. Set the mounted
   `pc-tmp` root to `0:0` mode `1777` and the mounted `mindroom-runtime` root
   to `0:0` mode `0700`. In the latter, stage `tmp` as guest `0:0` mode `1777`
   and `llm_requests` as guest `basnijholt:users` mode `0700`. Copy the quiesced
   logs with `rsync -aHAX --numeric-ids` from a guest-ID or verified idmapped
   view. Verify bytes, ACLs, modes and actual guest IDs; don't guess a shift.
   Park the original guest paths privately and leave empty mount targets.
4. Unmount the staging paths. Enable the provisioned `local.pcScratch.tmp` and
   `local.pcScratch.mindroom` gates in the **bare `pc`** module list in
   [flake.nix](flake.nix). Use `nixos-rebuild boot` with comin still disabled,
   then reboot. Use `findmnt --mountpoint` to confirm `/tmp` is
   `zroot/scratch/pc-tmp` from the initrd and `/var/lib/mindroom-scratch` is
   `zroot/scratch/mindroom-runtime`. Check their owner, mode and space. If the
   boot mount fails, use the maintenance rollback entry or console/rescue.
   Never recreate missing device sources underneath an unmounted dataset.
5. With MindRoom **stopped**, add the required shifted disks. Leave its
   existing `worktrees` device alone.

   ```bash
   incus config device add mindroom scratch-tmp disk source=/var/lib/mindroom-scratch/tmp path=/tmp shift=true required=true
   incus config device add mindroom scratch-llm-requests disk source=/var/lib/mindroom-scratch/llm_requests path=/home/basnijholt/.mindroom-chat/mindroom_data/logs/llm_requests shift=true required=true
   ```

   Boot the guest and verify both exact mounts, sticky `/tmp`, private log
   permissions, service-user access and unchanged paths for sibling data.
   Restore guest autostart after validation. Keep PC comin disabled until its
   desired `main` evaluates to the same gate values as the booted entry; then
   install and boot that matching config with comin enabled.

## Seed and verify backups

After verifying the guest mounts, seed with `systemctl start mindroom-request-archive`.
Check `journalctl -u mindroom-request-archive` for failures, the private modes
below, and that the original paths read the same bytes via their links. On
conflict, the job leaves the scratch copy intact; keep both and investigate.

The persistent 00:45 local timer catches up late finals, but is not ordered
with the NAS pull at 01:15 plus jitter. Active logs and finals not yet archived
and pulled are still vulnerable to PC disk failure. Verify the seed from a NAS
restore of PC `zroot/var` (Incus dir pool), without scratch. Use only finalized
archive names; ignore hidden rsync temp files from interrupted runs. Verify
neither scratch dataset appears in new snapshots or replicas.

## Rollback or restore

Stop writers and the guest before changing paths or devices. Keep protected,
verified copies of new scratch data and the durable archives. Remove only the
added devices if rolling back to ordinary guest paths, and boot the maintenance
rollback entry for PC `/tmp`; never unmount a running `/tmp`.

A restored rootfs can contain device definitions but not external scratch.
Before recovery/startup, either recreate the verified mounts and required
sources (with the original ownership and modes), or omit those devices and
restore into ordinary guest paths. Keep PC gates off if scratch is absent.
Restore unique logs from the protected copies. Before adopting restored
archives, verify guest owner `basnijholt:users`, mode `0700` on
`/var/lib/mindroom-request-archives`, and mode `0600` on its regular archives.
Recreate links by basename to `/var/lib/mindroom-request-archives/<basename>`
(guest-absolute). With the disks enabled, write links into the external
`/var/lib/mindroom-scratch/llm_requests` source on the PC, not the hidden guest
mount target. Without the disks, write links into the ordinary guest log leaf.
Never clobber an existing path; compare bytes and keep conflicts separately.
Verify readers and backups before resuming. Keep all old copies and history.
