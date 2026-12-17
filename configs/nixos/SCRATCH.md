# Offline scratch cutover and recovery

Merging this config does not move data or attach disks. The PC gates default off;
Incus devices and NAS datasets are provisioned separately, during maintenance.
Do not mount over a running path, including either `/tmp`, or add devices to a
running guest. **Do not provision or enable the NAS scratch while the NAS is
degraded, resilvering, or short of space.**

## Prepare

- Stop writers (including agents, builds, and log writers), record and disable
  guest autostart, and keep a console and the last bootable generation.
  If rebooting during staging, use maintenance boot: the NAS boot helper reapplies
  dev-lxc autostart. Record the Incus devices, IDs and ZFS properties. Back up
  unique files, untracked/uncommitted work, local-only commits and worktree Git
  metadata to independent protected storage; verify the copy is restorable.
  Preserve the existing `llm_requests` logs privately. Scratch itself is not a
  backup, and this change does not discard any old data or snapshots.
- Check `zpool status`, `zpool list`, and `zfs list -o space`. Budget space for
  both copies, existing snapshots and holds, and future writes; use explicit
  scratch limits and leave pool headroom. For `dev-lxc`, verify
  `zfs get refquota ssd/incus/containers/dev-lxc` (baseline: 500 GiB). Before
  enabling, plan an explicit split of that budget: the Incus root `refquota`
  plus the scratch `quota` must not exceed 500 GiB. Any smaller root limit needs
  a matching reviewed change to the declared Incus root size, or the NAS helper
  will restore it. Check both copies fit during staging and the root fits its
  proposed limit, including any retained rollback copy; if not, stop. Snapshots
  still count against pool capacity even when not charged to a `refquota`.
- Work from quiesced filesystems. Stage copies using `rsync -aHAX --numeric-ids`
  from a view with the correct IDs (a guest-ID view or a verified idmapped
  rootfs). Verify contents, ACLs, modes and guest UID/GID, not a guessed shift
  offset. Park the original guest directories under distinct names and recreate
  only empty targets as needed. For `/tmp`, preserve any
  unique files separately, not stale sockets, locks, or other runtime state.

## Bare PC and mindroom

Before staging, run `comin suspend` on the bare PC and use `comin status` to
confirm it is suspended and any in-flight deployment has finished. Suspension
does not survive reboot. In the local maintenance config, set
`services.comin.enable = lib.mkForce false`. First install a rollback entry
with the prior gate values using `nixos-rebuild boot`, not `switch`. Keep the
original generation for rescue.

1. Reuse `zroot/scratch` from #159. Create legacy datasets
   `zroot/scratch/pc-tmp` and `zroot/scratch/mindroom-runtime` as needed
   (`zfs create -o mountpoint=legacy …`). Leave `zroot/tmp` alone. Mount at empty
   staging paths first. Set the **mounted** `pc-tmp` root to `0:0` mode `1777`.
   Set the **mounted** `mindroom-runtime` root to `0:0` mode `0700` before
   populating it. Inside it, create `tmp` (`0:0`, `1777` as seen by the guest).
   Copy and verify the old log leaf as `llm_requests`, preserving file metadata.
   After the copy, set the leaf itself to the guest service user/group and
   `0700`; keep staging and parked logs private.
2. In the bare `pc` module list in [flake.nix](flake.nix), not the shared
   `hosts/pc/default.nix`, enable `local.pcScratch.tmp` and/or
   `local.pcScratch.mindroom` once the corresponding dataset is ready. Unmount
   the staging mounts; install the cutover entry with comin still disabled
   using `nixos-rebuild boot`, not `switch`. Reboot. With the `/tmp` gate
   enabled, `/tmp` must be `zroot/scratch/pc-tmp` from the initrd.
   The optional guest source filesystem mounts at `/var/lib/mindroom-scratch`
   before Incus. Verify the mount first; do not create the source subdirectories
   in the directory underneath it. If the initrd mount fails, boot the
   maintenance rollback entry or use rescue media to repair it before retrying.
3. With mindroom stopped and the sources mounted, add these devices to the
   instance (leave the existing `worktrees` device alone):

   ```bash
   incus config device add mindroom scratch-tmp disk source=/var/lib/mindroom-scratch/tmp path=/tmp shift=true required=true
   incus config device add mindroom scratch-llm-requests disk source=/var/lib/mindroom-scratch/llm_requests path=/home/basnijholt/.mindroom-chat/mindroom_data/logs/llm_requests shift=true required=true
   ```

   Only this log leaf leaves the replicated rootfs. Other logs, lab data,
   chats, state and databases must stay in their original filesystems.

## NAS and dev-lxc

1. Confirm the new Sanoid and both Syncoid policies are in place *before*
   creating scratch. Create `ssd/scratch` as a `canmount=off,mountpoint=none`
   parent and `ssd/scratch/dev-lxc` with `canmount=on`, native mountpoint
   `/mnt/ssd/scratch/dev-lxc` and the agreed quota. Check that both inherit the
   `ssd` encryption root (`zfs get encryptionroot,keystatus,canmount,mounted,mountpoint …`).
   The unlock receiver mounts the SSD subtree, and `nas-wait-zfs-unlock` waits
   for it before Incus starts. A required disk prevents dev-lxc starting if its
   source is absent; never create it on the underlying SSD filesystem. If the
   wait stalls, use the console to diagnose the key/import/mount. To roll back
   an unmounted scratch dataset that is blocking boot, run
   `zfs set canmount=noauto ssd/scratch/dev-lxc` from the console. Change only
   that dataset and keep the backup exclusions active. Let the normal unlock
   gate finish and Incus come up; leave dev-lxc stopped while removing the
   scratch disk and restoring the parked paths as below. Never create a
   substitute source directory or bypass the unlock gate.
2. Set the **mounted** `ssd/scratch/dev-lxc` root to `0:0` mode `0700` before
   populating it. Inside it, create `worktrees` owned by the dev user and
   stage the old `~/repos/worktrees` into it. Create an empty, user-owned
   `worktrees/.uv-cache` with mode `0700`. With the guest stopped, attach exactly
   one disk and replace its parked `~/.cache/uv` with a symlink to
   `/home/basnijholt/repos/worktrees/.uv-cache` in the offline guest rootfs.
   This also works for non-login processes using uv's default cache path;
   check that `UV_CACHE_DIR` or `XDG_CACHE_HOME` does not redirect those jobs.

   ```bash
   incus config device add dev-lxc scratch-worktrees disk source=/mnt/ssd/scratch/dev-lxc/worktrees path=/home/basnijholt/repos/worktrees shift=true required=true
   ```

   Do not use a second bind mount for the cache: Linux will reject a hardlink
   across mount boundaries even when both sources are on one ZFS dataset.
   For environments outside the worktrees mount, uv falls back to copies that
   count against the rootfs quota. No other paths are moved or excluded.

## Verify before resuming; rollback or restore

- Check exact mounts with `findmnt` on each host and in each guest. On the
  hosts, use `stat -c '%u:%g %a %n'` to verify `/var/lib/mindroom-scratch` on PC and
  `/mnt/ssd/scratch/dev-lxc` on NAS are both `0:0` mode `0700`, and PC `/tmp`
  is `0:0` mode `1777` if enabled. Check `/tmp` headroom with `df -h /tmp` on PC
  and in mindroom. Incus binds only the children, so guest users do not need
  access to the host-side parents. In each guest, check owners, sticky `/tmp`
  where mounted, private log/cache modes and service-user writes. In mindroom
  confirm the copied log data is visible and sibling data stays on the rootfs.
  In dev-lxc validate the worktrees (`git worktree list`, `git status`) and,
  as the user in a non-login session, check `readlink -f "$(uv cache dir)"`
  ends at the new `worktrees/.uv-cache`.
  Create a new disposable probe file there and use `ln` to link it into a
  disposable worktree directory: `stat -c '%d:%i %h'` must show the same device
  and inode and a link count of 2 for both. Matching device alone is not enough.
- After scheduled runs, check new `zfs list -t snapshot` entries: none on the
  scratch subtrees or their backup mirrors, normal fresh snapshots on other
  datasets (including Incus), and only daily Sanoid `autosnap_*` snapshots on
  the NAS `dev-lxc` root, with three retained. Syncoid and Incus snapshots are
  outside that retention rule. `nix-cache` stays excluded from both mirrors. B2
  still reads only the docker mirror; Time Machine is unchanged. Per-dataset
  snapshots are not atomic across SSD; use app-consistent copies
  where coordinated restores are needed. Sanoid names are not Incus-managed
  snapshots and can block Incus rollback past them; don't clear them to force
  a rollback. Prefer testing a restore into a separate dataset/instance.
  For new SSD datasets included in the NUC mirror, verify their first
  `autosnap_*` before NUC replication (`--no-sync-snap`); Sanoid's dataset
  discovery cache can delay the first snapshot.
- If validation fails, stop writers again before changing any mount or device.
  Secure any new unique writes; remove only the added guest devices and restore
  the parked paths and uv cache layout while stopped. Revert the PC gates by
  booting the maintenance rollback entry, not by unmounting a running `/tmp`.
  Keep both copies until verified. Retain the NAS snapshot and replication
  exclusions as long as `ssd/scratch` exists; never run the old policy against
  it. Parked copies on replicated datasets can still be backed up and pin
  space. Review their retirement separately after verifying backups and rollback.
- After verifying either cutover or rollback, restore and verify the recorded
  guest autostart settings. Keep comin disabled until both PC scratch gates in
  its desired `main` configuration match the booted generation. Check both by
  evaluating that revision for `pc`, not the staging checkout. Then install and
  boot the matching configuration with comin enabled.
- A rootfs or pool restore can recover Incus device definitions but **not** the
  external scratch contents. Before `incus admin recover` or guest startup,
  recreate and verify the external mounts, private host roots and source
  subdirectories, or omit the scratch devices and deliberately restore the
  original backed-up paths.
  Start with the PC gates off if its scratch datasets are absent. Restore
  unique work and private logs from the protected copies; rebuild disposable
  environments and caches. Never substitute host directories to get past a
  missing mount.
