# Split Docker storage (offline opt-in)

Classic rootful Docker 29 `overlay2`, without the containerd image store or
daemon-wide `userns-remap` (which relocates the volumes directory). The
runtime filesystem holds images, containers and writable layers and is
**not** snapshotted or replicated. A separate filesystem at
`/var/lib/docker/volumes` holds all volumes and `metadata.db`. Do not NFS-export
it. ZFS mirrors are the authoritative POSIX restore; encrypted B2 is a
secondary crash-consistent file sync, not a POSIX or DB-consistent backup.
Sanoid snapshots datasets separately, not atomically across the guest, data,
stacks and volumes. Keep logical DB dumps for application-consistent recovery.
The NAS and guest gates are off by default; merging does not move anything.

## Before cutover

- Confirm the source and backup pools are healthy and have headroom for
  staging, images, growth and rollback. Preserve existing snapshots; do not
  delete them for space.
- Verify offline restores from the ZFS mirrors; make and verify separate
  logical DB dumps (including Nextcloud AIO Postgres) and inventory recovery
  secrets without copying them into this repo. Check `acltype`, `xattr` and
  `encryptionroot` on the source/destination datasets, NUC `zroot/backups`
  headroom, and whether seeding encrypted B2 fits the 36 h watchdog window.
- Confirm the existing store is classic `overlay2` with `docker info`; this is
  not a storage-driver migration. Make a fresh, private inventory of all volumes,
  container-to-anonymous-volume bindings (stored in `/var/lib/docker/containers`,
  not in the volumes backup), external networks, pinned image references, and
  writable layers (`docker diff`). Export local/unpullable images and preserve
  anything else unrebuildable.
  Do not exclude cache-named volumes without a separate audit.
- Suspend comin on **both nas and docker-lxc**, confirm no deploy is in flight,
  and use maintenance boot generations with comin disabled (suspension does
  not survive reboot). Keep a known-good rollback generation and console access.
  Disable automatic starts of both `docker.service` and `docker.socket` in
  the guest maintenance generations. Exclude other operators/jobs from starting
  the guest during staging or rollback.
- Set both Incus autostart flags for `docker` (`boot.autostart` and
  `user.autostart`) to `false` before each NAS reboot during maintenance.
  After each boot, wait for `nas-apply-incus-config` to finish, then set both
  flags back to `false`: reconciliation can turn them on again.

## Provision and stage

1. While the `docker` Incus instance is still running, quiesce application
   writers and stop `docker.service` and `docker.socket` inside the guest.
   There, use `nixos-rebuild boot`, **never `switch`**, to install the split
   maintenance generation (`local.dockerStorage.enable = true`). LXC has no
   boot menu: verify `/sbin/init` points to the intended generation's `init`.
   Then stop the instance and leave it stopped through copying and device setup.
2. Boot the NAS with `local.nasDockerStorageSplit.enable = true` and
   `local.nasDockerStorageSplit.guestIntegration = false` **before** creating
   scratch. Verify the Sanoid and both Syncoid exclusions.
3. Create `ssd/scratch` with `canmount=off mountpoint=none`; create
   `ssd/scratch/docker` mounted at `/mnt/ssd/scratch/docker` with an explicit
   quota that leaves space for the durable datasets. Create `ssd/docker/volumes`
   at `/mnt/ssd/docker/volumes` with the source's ACL/xattr semantics and verify
   encryption inheritance. Verify both exact writable ZFS mounts before copying.
4. From a verified offline, guest-ID view of the stopped instance's rootfs,
   copy the entire old `volumes/` to the new volumes dataset with
   `rsync -aHAXS --numeric-ids`, preserving `metadata.db` and all volumes.
   Copy the rest of `/var/lib/docker/` with the same flags and
   `--exclude='/volumes/'` to the runtime dataset for Day-1 anonymous bindings.
   Verify contents and IDs, park the old guest tree intact, and leave empty
   mount targets (including `volumes/` in the new runtime dataset).
5. Verify a Sanoid autosnap on `ssd/docker/volumes` taken **after copying**:
   it must have a non-empty `metadata.db` and match the private inventory.
   Record its snapshot GUID in the inventory, run `nas-replicate-ssd-to-nuc`
   (`--no-sync-snap`), and confirm the NUC received that GUID. Run
   `nas-replicate-ssd-local`; confirm a snapshot and exact read-only mount of
   `tank/backups/ssd/docker/volumes` with the expected files **before starting
   the guest**, so the recursive Incus tank bind sees the volume mirror.
6. With `docker` **Stopped**, boot the NAS with
   `local.nasDockerStorageSplit.guestIntegration = true` (the default). Verify
   `nas-apply-incus-config` succeeded and inspect the two required, unshifted,
   nonrecursive disks (`docker-runtime`, `docker-volumes`). The helper refuses
   mismatched devices on a running instance. With autostart off again, reconfirm
   the exact read-only tank volumes mount after this NAS boot, then manually
   start the guest into the maintenance generation installed in step 1.

## Verify and restore

- Use `findmnt -R /var/lib/docker` to verify the two datasets. Manually start
  `docker.socket` and `docker.service`, then confirm `overlay2` with `docker info`.
  Check the guest's `docker-b2-volumes-preflight`, seed
  the B2 job, and verify replication/watchdog freshness. Check volumes and
  anonymous bindings against the inventory, plus DB/app integrity and external
  networks.
- While still in maintenance, stop writers and both Docker units. With a
  required mount absent, direct service start and socket start must fail.
  Also test stopping only the daemon, removing the volumes mount while it is
  stopped, and requesting Docker through the existing socket: activation must
  fail. Restore the mount before restarting. Never unmount under a running daemon.
- Restore-test on an isolated host. First restore the guest rootfs, data,
  stacks and volumes from tank snapshots for exact POSIX state. For B2 file
  recovery use `--links`, reapply ownership/modes (`chown`/`chmod`) and other
  metadata, and use logical DB dumps where file sync is insufficient.
- Recreate blank scratch and mount the restored volumes. Validate `metadata.db`
  and the volume inventory, then recreate external networks and pull the pinned
  images (or load archived ones). Use the recorded bindings to declare restored
  anonymous volumes as existing external volumes in Compose before recreating
  containers with Compose Farm (`cf`). Verify application and DB integrity and
  record the restore results with the inventory.
- Keep a verified rollback copy. Retire the parked old runtime from the
  backed-up guest root only after a successful restore test and separate
  explicit approval. Leave existing snapshots intact.

After verification, [exit maintenance](#exit-maintenance).

## Roll back

1. While the guest is still running, quiesce writers and stop both Docker
   units. Inside the guest, use `nixos-rebuild boot` to install the unsplit
   maintenance generation (`local.dockerStorage.enable = false`, with B2
   volumes sync off).
   Verify `/sbin/init` points to that generation's `init`, then stop the instance.
2. Save and verify any *new* durable writes; if needed, stage the current
   runtime and volumes into an ordinary guest tree with the same offline
   rsync procedure. Before detaching the disks, boot the NAS with
   `local.nasDockerStorageSplit.enable = true` and
   `local.nasDockerStorageSplit.guestIntegration = false` to stop split disk
   reconciliation and B2 checks without dropping the scratch exclusions.
3. With the guest still stopped and autostart off again, remove only the two
   added Incus devices and reinstate the parked or verified updated tree.
   Start the guest into the prepared unsplit generation. Retain copies and
   snapshots, verify the restored layout and backups, then
   [exit maintenance](#exit-maintenance).

## Exit maintenance

1. For either outcome, quiesce writers and stop both Docker units. While the
   guest is still running, use `nixos-rebuild boot` to install the normal
   guest generation with `docker.service` and `docker.socket` activation
   restored. Use `nixos-rebuild boot` for the matching normal NAS generation
   too. On rollback, keep the NAS settings from [rollback step 2](#roll-back):
   `local.nasDockerStorageSplit.enable = true` to keep scratch excluded while
   it exists, and `local.nasDockerStorageSplit.guestIntegration = false` to
   prevent reattaching the split devices. Keep comin disabled for verification;
   do not use `switch`.
2. Stop the guest, set and verify both Incus autostart flags are `true`, and
   boot the NAS. Verify that the guest and Docker start as intended and that
   mounts, applications and backups match the chosen layout.
3. Resume comin only after verification and once signed `main` agrees with
   the desired NAS and guest settings. Use `nixos-rebuild boot` and a reboot
   if re-enabling comin requires another generation.

## Second physical ZFS host (HP example)

Create a quota-limited `zroot/scratch/docker` and durable
`zroot/var/docker-volumes` with `mountpoint=legacy` and provision verified
`metadata.db` before boot. Use the same offline copy/validation procedure:

```nix
{
  imports = [ ./optional/docker-storage.nix ]; # relative to configs/nixos
  local.dockerStorage = {
    enable = true;
    runtime.mount = { device = "zroot/scratch/docker"; fsType = "zfs"; };
    volumes.mount = { device = "zroot/var/docker-volumes"; fsType = "zfs"; };
  };
  services.sanoid.datasets."zroot/scratch" = {
    autosnap = false;
    autoprune = false;
    recursive = true;
  };
}
```

HP's NAS pull already replicates `zroot/var` recursively, not `zroot/scratch`.
On unreplicated hosts such as Hetzner, arrange and restore-test separate volume
backups before opting in. Declarative mounts are noncritical to boot/SSH, but
both are required to pass the Docker start guard.
