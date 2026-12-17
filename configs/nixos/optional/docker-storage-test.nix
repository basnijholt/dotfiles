{
  pkgs,
  nasSystem,
  guestSystem,
  hp,
}:

let
  inherit (pkgs) lib;
  guestConfig =
    docker:
    (guestSystem.extendModules {
      modules = [
        {
          local.dockerStorage.enable = lib.mkForce true;
          local.dockerB2Backup.includeVolumes = lib.mkForce true;
          virtualisation.docker = docker;
        }
      ];
    }).config;
  guest = guestConfig { };
  # Fixture states must not inherit the deployed NAS's split settings.
  nasConfig =
    enable: guestIntegration:
    (nasSystem.extendModules {
      modules = [ {
        local.nasDockerStorageSplit = {
          enable = lib.mkForce enable;
          guestIntegration = lib.mkForce guestIntegration;
        };
      } ];
    }).config;
  legacyNas = nasConfig false false;
  maintenanceNas = nasConfig true false;
  nas = nasConfig true true;
  guestIntegrationUnits = [
    "nas-apply-incus-config"
    "nas-b2-backup"
    "nas-b2-backup-watchdog"
  ];
  ssdReplicationUnits = [
    "nas-replicate-ssd-local"
    "nas-replicate-ssd-to-nuc"
  ];
  rejectsDockerSetting =
    hint: docker:
    lib.any (a: !a.assertion && lib.hasInfix hint a.message) (guestConfig docker).assertions;
  rejectsUserns = rejectsDockerSetting "userns-remap";
  zfsNode = {
    boot.supportedFilesystems = [ "zfs" ];
    networking.hostId = "8425e349";
    virtualisation.emptyDiskImages = [ 2048 ];
    virtualisation.memorySize = 2048;
  };
  # Also runnable under emulation where /dev/kvm isn't available.
  vmTest = test: pkgs.testers.runNixOSTest ({ requiredFeatures.kvm = false; } // test);
  checkedHosts = { inherit nas guest hp; };
  needsGuard =
    unit:
    lib.elem "docker-storage-guard.service" unit.requires
    && lib.elem "docker-storage-guard.service" unit.after;
  hpVolumes = hp.fileSystems."/var/lib/docker/volumes";
  b2Script = guest.systemd.services.rclone-b2-backup.script;
in
{
  docker-storage-eval =
    assert guest.virtualisation.docker.daemon.settings.storage-driver == "overlay2";
    assert rejectsDockerSetting "storage-driver=overlay2" { storageDriver = null; };
    assert rejectsDockerSetting "storage-driver=overlay2" { daemon.settings.storage-driver = lib.mkForce "vfs"; };
    assert lib.all (extraOptions: rejectsDockerSetting "--storage-driver/-s" { inherit extraOptions; }) [
      "--storage-driver overlay2"
      "--storage-driver=overlay2"
      "-s overlay2"
      "-s=overlay2"
      "-soverlay2"
    ];
    assert !guest.virtualisation.docker.daemon.settings.features.containerd-snapshotter;
    assert rejectsUserns { daemon.settings.userns-remap = "default"; };
    assert rejectsUserns { extraOptions = "--userns-remap default"; };
    assert rejectsUserns { extraOptions = "--userns-remap=default"; };
    assert needsGuard guest.systemd.services.docker && needsGuard guest.systemd.sockets.docker;
    assert
      lib.hasInfix "docker-b2-volumes-preflight" b2Script
      && lib.hasInfix "b2-encrypted:/volumes" b2Script;
    assert nas.services.sanoid.datasets.ssd.recursive == true;
    assert !nas.services.sanoid.datasets."ssd/scratch".autosnap;
    assert !maintenanceNas.services.sanoid.datasets."ssd/scratch".autosnap;
    assert lib.all (
      name:
      lib.hasInfix "--exclude-datasets=^ssd/scratch($|/)" nas.systemd.services.${name}.script
      && maintenanceNas.systemd.services.${name}.script == nas.systemd.services.${name}.script
    ) ssdReplicationUnits;
    assert lib.all (
      name:
      let
        legacyScript = legacyNas.systemd.services.${name}.script;
      in
      maintenanceNas.systemd.services.${name}.script == legacyScript
      && nas.systemd.services.${name}.script != legacyScript
    ) guestIntegrationUnits;
    assert hp.fileSystems."/var/lib/docker".device == "zroot/scratch/docker";
    assert hpVolumes.device == hp.local.dockerStorage.volumes.expectedSource;
    assert hp.local.dockerStorage.volumes.expectedFsType == "zfs";
    assert lib.all (option: lib.elem option hpVolumes.options) [
      "nofail"
      "x-systemd.before=local-fs.target"
    ];
    assert
      hp.systemd.services.docker-storage-guard.wants == [
        "var-lib-docker.mount"
        "var-lib-docker-volumes.mount"
      ];
    assert !hp.services.sanoid.datasets."zroot/scratch".autosnap;
    # Evaluate real toplevel assertions without building or referring to the host closures.
    pkgs.writeText "docker-storage-eval" (
      builtins.toJSON (
        lib.mapAttrs (
          _: host: builtins.unsafeDiscardStringContext host.system.build.toplevel.drvPath
        ) checkedHosts
      )
    );

  docker-storage-guard = vmTest {
    name = "docker-storage-guard";
    nodes.machine = { ... }: {
      imports = [
        zfsNode
        ./docker-storage.nix
      ];
      virtualisation = {
        cores = 2;
        # Avoid Docker's short timeout for its embedded containerd under TCG.
        containerd = {
          enable = true;
          settings.disabled_plugins = [ "io.containerd.grpc.v1.cri" ];
        };
        docker = {
          enable = true;
          daemon.settings.containerd = "/run/containerd/containerd.sock";
        };
      };
      systemd.services.docker = {
        after = [ "containerd.service" ];
        requires = [ "containerd.service" ];
      };
      local.dockerStorage = {
        enable = true;
        volumes = {
          expectedSource = "ssd/volumes";
          expectedFsType = "zfs";
        };
      };
    };
    testScript = ''
      root = "/var/lib/docker"
      volumes = f"{root}/volumes"
      mount_runtime = f"mount -t zfs ssd/runtime {root} && mkdir -p {volumes}"
      mount_volumes = f"mount -t zfs ssd/volumes {volumes}"
      stop = "systemctl stop docker.service docker.socket"

      def refuse():
          machine.succeed("systemctl reset-failed")
          machine.fail("systemctl start docker.socket")
          machine.succeed("systemctl is-failed docker-storage-guard.service")
          machine.fail("systemctl start docker.service")
          machine.fail("systemctl is-active docker.service")

      def ready():
          machine.succeed("systemctl reset-failed", "systemctl start docker.socket docker.service")
          machine.succeed("docker info --format '{{.Driver}}' | grep -Fx overlay2")
          machine.succeed("test $(docker volume ls --format '{{.Name}}') = retained")
          machine.succeed(f"grep -Fx kept {volumes}/retained/_data/payload")
          machine.fail("systemctl is-active docker-storage-guard.service")

      machine.wait_for_unit("multi-user.target")
      machine.succeed("systemd-analyze verify docker-storage-guard.service docker.socket docker.service")
      refuse()  # neither mount exists
      machine.succeed("modprobe zfs", "zpool create -O mountpoint=none ssd /dev/vdb")
      machine.succeed("zfs create -o mountpoint=legacy ssd/runtime", "zfs create -o mountpoint=legacy ssd/volumes")
      machine.succeed(f"mkdir -p {root}", mount_runtime, f"echo placeholder > {volumes}/metadata.db")
      refuse()  # only runtime mounted
      machine.succeed(mount_volumes)
      refuse()  # no metadata.db
      machine.succeed(f"umount {volumes}", f"umount {root}", f"mkdir -p {volumes}", mount_volumes,
                      f"echo fixture > {volumes}/metadata.db")
      refuse()  # only volumes mounted
      machine.succeed(mount_runtime, f"findmnt --nofsroot -n -M {volumes} -o SOURCE | grep -Fx ssd/volumes",
                      f"grep -Fx placeholder {volumes}/metadata.db")
      refuse()  # volumes is still in mountinfo, but the runtime mount hid it
      machine.succeed("journalctl -u docker-storage-guard.service | grep -F 'is not the visible mount'")
      machine.succeed(f"umount {root}", f"umount {volumes}",
                      f"mount -t zfs ssd/volumes {root}", f"mkdir -p {volumes}",
                      f"mount -t zfs ssd/runtime {volumes}")
      refuse()  # swapped datasets (runtime carries a placeholder metadata.db)
      machine.succeed("journalctl -u docker-storage-guard.service | grep -F 'expected ssd/volumes, got ssd/runtime'")
      machine.succeed(f"umount {volumes}", f"umount {root}", "mkdir -p /var/lib/volumes",
                      f"mount --bind /var/lib {root}", mount_volumes, f"echo fixture > {volumes}/metadata.db")
      refuse()  # runtime is a bind mount of its parent (same MAJ:MIN)
      machine.succeed("journalctl -u docker-storage-guard.service | grep -F 'must be distinct filesystems'")
      machine.succeed(f"umount {volumes}", f"umount {root}", mount_runtime,
                      f"mount -t zfs -o ro ssd/volumes {volumes}")
      refuse()  # correct source and non-empty metadata, but read-only
      machine.succeed(f"umount {volumes}", mount_volumes, f"rm {volumes}/metadata.db")

      # Seed a real Docker volume and Bolt database before enabling the guarded units.
      machine.succeed("""
        printf '%s' '{"features":{"containerd-snapshotter":false}}' > /run/docker-seed.json
        systemd-run --unit=docker-seed --property=Type=notify "$(command -v dockerd)" --config-file=/run/docker-seed.json \\
          --containerd=/run/containerd/containerd.sock --storage-driver=overlay2 --host=unix:///run/docker-seed.sock
      """)
      machine.succeed("docker -H unix:///run/docker-seed.sock volume create retained", "systemctl stop docker-seed")
      machine.succeed(f"echo kept > {volumes}/retained/_data/payload", f"echo scratch > {root}/scratch-marker")
      ready()
      machine.succeed(stop, f"umount {volumes}", f"umount {root}", "zfs destroy ssd/runtime",
                      "zfs create -o mountpoint=legacy ssd/runtime", mount_runtime, mount_volumes)
      machine.fail(f"test -e {root}/scratch-marker")
      ready()

      # The socket is still listening when the daemon is stopped. Its next client
      # must not start Docker after a mount was removed.
      machine.succeed("systemctl stop docker.service", f"umount {volumes}", "systemctl is-active docker.socket")
      machine.fail("timeout 15 docker info")
      machine.succeed("systemctl is-failed docker-storage-guard.service")
      machine.fail("systemctl is-active docker.service")
      machine.succeed(stop)
      refuse()
    '';
  };

  docker-storage-replication = vmTest {
    name = "docker-storage-replication";
    nodes.machine = { ... }: {
      imports = [ zfsNode ];
      virtualisation.cores = 2;
      virtualisation.emptyDiskImages = lib.mkForce [
        2048
        2048
      ];
      services.timesyncd.enable = false;
      services.sanoid = {
        enable = true;
        inherit (nas.services.sanoid) package templates;
        datasets = lib.filterAttrs (
          name: _: name == "ssd" || lib.hasPrefix "ssd/" name
        ) nas.services.sanoid.datasets;
      };
      systemd.services = {
        sanoid.serviceConfig = lib.mapAttrs (_: lib.mkForce) nas.systemd.services.sanoid.serviceConfig;
        nas-replicate-ssd-local = {
          inherit (nas.systemd.services.nas-replicate-ssd-local) path script serviceConfig;
        };
      };
      systemd.timers.sanoid.wantedBy = lib.mkForce [ ];
    };
    testScript = ''
      machine.wait_for_unit("multi-user.target")
      machine.succeed("modprobe zfs", "zpool create -O mountpoint=/mnt/ssd ssd /dev/vdb",
                      "zpool create -O mountpoint=/mnt/tank tank /dev/vdc")
      machine.succeed("zfs create -p ssd/docker/volumes", "zfs create -p ssd/incus/containers/dev-lxc")
      machine.succeed("zfs create -p tank/backups/ssd", "mkdir /mnt/tank/backups/ssd/{docker,incus}",
                      "zfs set readonly=on tank/backups/ssd")
      machine.succeed("""
        set -e
        now=$(date +%s)
        for days in 8 7 6 5 4; do
          date -s "@$((now-days*86400))"
          zfs snapshot "ssd/incus/containers/dev-lxc@autosnap_$(date -u +%Y-%m-%d_%H:%M:%S)_daily"
        done
        date -s "@$now"
      """)
      machine.fail("zfs list ssd/scratch")
      machine.succeed("systemctl start sanoid")
      # Check retention before Syncoid adds a non-Sanoid snapshot.
      machine.succeed("zfs list -H -t snapshot -o name -d 1 ssd/incus/containers/dev-lxc > /tmp/dailies",
                      "test $(wc -l < /tmp/dailies) = 3", "test $(grep -c '_daily$' /tmp/dailies) = 3")
      machine.succeed("zfs create -o canmount=off -o mountpoint=none ssd/scratch",
                      "zfs create -o mountpoint=/mnt/ssd/scratch/docker ssd/scratch/docker",
                      "zfs create ssd/docker/new", "echo durable > /mnt/ssd/docker/volumes/metadata.db")
      # Simulate the next run after Sanoid's 20-minute dataset cache expires.
      machine.succeed('date -s "@$(( $(date +%s) + 21*60 ))"')
      machine.succeed("systemctl start sanoid", "systemctl start nas-replicate-ssd-local")
      machine.succeed("zfs list -H -r -t snapshot -o name ssd > /tmp/snapshots",
                      "! grep -E '^ssd/scratch([/@]|$)' /tmp/snapshots")
      machine.fail("zfs list tank/backups/ssd/scratch")
      for dataset in ["docker/volumes", "docker/new", "incus/containers/dev-lxc"]:
          for pool in ["ssd", "tank/backups/ssd"]:
              machine.succeed(f"zfs list -H -o name -t snapshot -d 1 {pool}/{dataset} | grep -F @autosnap_")
      machine.succeed("test \"$(zfs get -H -o value mounted,readonly tank/backups/ssd/docker/volumes)\" = $'yes\\non'",
                      "grep -Fx durable /mnt/tank/backups/ssd/docker/volumes/metadata.db")
    '';
  };

  docker-storage-b2-preflight = vmTest {
    name = "docker-storage-b2-preflight";
    nodes.machine = { ... }: {
      imports = [
        zfsNode
        ./docker-storage.nix
        ../hosts/docker-lxc/rclone-b2-backup.nix
      ];
      local.dockerB2Backup.includeVolumes = true;
    };
    testScript = ''
      dataset = "tank/backups/ssd/docker/volumes"
      path = f"/mnt/{dataset}"
      check = "docker-b2-volumes-preflight"
      machine.wait_for_unit("multi-user.target")
      machine.succeed("modprobe zfs", "zpool create -O mountpoint=/mnt/tank tank /dev/vdb",
                      f"zfs create -p {dataset}", f"echo copied > {path}/metadata.db")
      machine.fail(check)  # correct dataset, but writable
      machine.succeed(f"zfs set readonly=on {dataset}", check)
      machine.succeed(f"zfs unmount {dataset}", f"mkdir -p {path}", f"echo stale > {path}/metadata.db")
      machine.fail(check)  # an unmounted placeholder, even with data
      machine.succeed("zfs create -o mountpoint=legacy tank/wrong", f"mount -t zfs tank/wrong {path}",
                      f"echo copied > {path}/metadata.db", f"umount {path}", f"mount -t zfs -o ro tank/wrong {path}")
      machine.fail(check)  # wrong source, even with metadata.db and read-only
      machine.succeed(f"umount {path}", f"rm {path}/metadata.db", f"zfs set readonly=off {dataset}",
                      f"zfs mount {dataset}", f"rm {path}/metadata.db", f"zfs set readonly=on {dataset}")
      machine.fail(check)  # empty dataset
      machine.succeed(f"zfs set readonly=off {dataset}", f"echo target > {path}/payload",
                      f"ln -s payload {path}/metadata.db", f"zfs set readonly=on {dataset}")
      machine.fail(check)  # metadata.db must not be a symlink
    '';
  };
}
