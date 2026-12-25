{
  description = "Bas's NixOS Configuration";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    home-manager = {
      url = "github:nix-community/home-manager";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    home-manager-pi = {
      url = "github:nix-community/home-manager/release-26.05";
      inputs.nixpkgs.follows = "nixos-raspberrypi/nixpkgs";
    };
    disko = {
      url = "github:nix-community/disko";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    comin = {
      url = "github:nlewo/comin/v0.14.0";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    ragenix = {
      url = "github:yaxitech/ragenix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    zfs-unlock = {
      url = "github:basnijholt/zfs-unlock";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    zfs-tenant = {
      url = "github:basnijholt/zfs-tenant";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    mindroom-sygnal = {
      url = "github:mindroom-ai/mindroom-sygnal";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    livekit-sfu-router = {
      url = "github:mindroom-ai/livekit-sfu-router";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    nixos-hardware = {
      url = "github:NixOS/nixos-hardware/master";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # NOTE: Do NOT use inputs.nixpkgs.follows here - nixos-raspberrypi needs
    # its own forked nixpkgs with boot.loader.raspberryPi support
    nixos-raspberrypi.url = "github:nvmd/nixos-raspberrypi/main";
  };

  outputs =
    {
      self,
      nixpkgs,
      home-manager,
      home-manager-pi,
      disko,
      comin,
      ragenix,
      zfs-unlock,
      zfs-tenant,
      mindroom-sygnal,
      livekit-sfu-router,
      nixos-hardware,
      nixos-raspberrypi,
      ...
    }:
    let
      lib = nixpkgs.lib;
      system = "x86_64-linux";
      pkgs = import nixpkgs { inherit system; };

      commonModules = homeManager: [
        ./configuration.nix
        homeManager.nixosModules.home-manager
        comin.nixosModules.comin
        (
          { pkgs, ... }:
          {
            services.comin.package =
              comin.packages.${pkgs.stdenv.hostPlatform.system}.comin.overrideAttrs
                (old: {
                  patches = (old.patches or [ ]) ++ [
                    ./common/comin-preemption.patch
                    ./common/comin-preemption-tests.patch
                  ];
                  doCheck = true;
                  checkPhase = ''
                    runHook preCheck
                    go test -v -vet=off -timeout 30s \
                      -run '^(TestNewGeneration|TestBuilderPreemption)$' \
                      ./internal/store ./internal/builder
                    runHook postCheck
                  '';
                });
          }
        )
        {
          home-manager.useGlobalPkgs = true;
          home-manager.useUserPackages = true;
        }
      ];

      mkHost =
        extraModules:
        lib.nixosSystem {
          inherit system;
          modules = commonModules home-manager ++ extraModules;
        };

      mkHostArm =
        extraModules:
        lib.nixosSystem {
          system = "aarch64-linux";
          specialArgs = { inherit mindroom-sygnal; };
          modules = commonModules home-manager ++ extraModules;
        };

      mkPi =
        piModule: extraModules:
        nixos-raspberrypi.lib.nixosSystem {
          specialArgs = { inherit nixos-raspberrypi; };
          modules = [ piModule ] ++ commonModules home-manager-pi ++ extraModules;
        };

      mkPiInstaller =
        piModule: extraModules:
        nixos-raspberrypi.lib.nixosInstaller {
          specialArgs = { inherit nixos-raspberrypi; };
          modules = [ piModule ] ++ extraModules;
        };

    in
    {
      nixosConfigurations = {
        pc = mkHost [
          disko.nixosModules.disko
          ./hosts/pc/disko.nix
          ./hosts/pc/default.nix
          ./hosts/pc/hardware-configuration.nix
          {
            options.local.pcScratch = {
              tmp = lib.mkEnableOption "the provisioned pc /tmp scratch dataset at boot";
              mindroom = lib.mkEnableOption "the provisioned host scratch for mindroom /tmp and llm_requests";
            };

            # Guest-only cutover in SCRATCH.md; the host /tmp gate stays off.
            config.local.pcScratch.mindroom = true;
          }
        ];

        # Local-only variant for `nixos-anywhere --vm-test`: the test harness
        # installs GRUB as removable, which asserts canTouchEfiVariables off.
        pc-vmtest = mkHost [
          disko.nixosModules.disko
          ./hosts/pc/disko.nix
          ./hosts/pc/default.nix
          ./hosts/pc/hardware-configuration.nix
          {
            boot.loader.efi.canTouchEfiVariables = lib.mkForce false;
            # pc's debugging.nix value collides with test-instrumentation.nix
            boot.kernel.sysctl."kernel.hung_task_timeout_secs" = lib.mkForce 600;
            # disko's test harness hardcodes 4GiB virtual disks; shrink swap so
            # the layout fits. The partition logic is identical, only the size.
            disko.devices.disk.main.content.partitions.swap.size = lib.mkForce "1G";
          }
        ];

        nuc = mkHost [
          disko.nixosModules.disko
          ./hosts/nuc/disko.nix
          ./hosts/nuc/default.nix
          ./hosts/nuc/hardware-configuration.nix
        ];

        hp = mkHost [
          disko.nixosModules.disko
          ./hosts/hp/disko.nix
          ./hosts/hp/default.nix
          ./hosts/hp/hardware-configuration.nix
        ];

        macbook-air-intel = mkHost [
          nixos-hardware.nixosModules.apple-t2
          disko.nixosModules.disko
          ./hosts/macbook-air-intel/disko.nix
          ./hosts/macbook-air-intel/default.nix
          ./hosts/macbook-air-intel/hardware-configuration.nix
        ];

        # Disko manages only the NAS boot disk. Existing data pools are imported
        # by name in the host config and must not be described with disko.
        nas = mkHost [
          disko.nixosModules.disko
          zfs-unlock.nixosModules.receiver
          zfs-tenant.nixosModules.host
          ./hosts/nas/disko.nix
          ./hosts/nas/default.nix
          ./hosts/nas/hardware-configuration.nix
        ];

        # Incus VM version of HP - same services/packages, VM-appropriate hardware
        hp-incus = mkHost [
          disko.nixosModules.disko
          ./hosts/hp/disko.nix
          ./hosts/hp/default.nix
          ./hosts/hp/incus-overrides.nix
        ];

        # Incus VM version of NUC - same services/packages, VM-appropriate hardware
        nuc-incus = mkHost [
          disko.nixosModules.disko
          ./hosts/nuc/disko.nix
          ./hosts/nuc/default.nix
          ./hosts/nuc/incus-overrides.nix
        ];

        # Incus VM version of PC - same services/packages, VM-appropriate hardware
        # GPU-dependent services (NVIDIA, CUDA, AI) build but won't function at runtime
        pc-incus = mkHost [
          disko.nixosModules.disko
          ./hosts/pc/disko.nix
          ./hosts/pc/default.nix
          ./hosts/pc/incus-overrides.nix
        ];

        # Lightweight development VM for Incus
        dev-vm = mkHost [
          disko.nixosModules.disko
          ./hosts/dev-vm/disko.nix
          ./hosts/dev-vm/default.nix
          ./hosts/dev-vm/hardware-configuration.nix
        ];

        # Google Compute Engine VM (x86_64): big dev box for coding agents.
        gce-dev = mkHost [
          disko.nixosModules.disko
          ./hosts/gce-dev/disko.nix
          ./hosts/gce-dev/default.nix
          ./hosts/gce-dev/hardware-configuration.nix
        ];

        # Development LXC container for Incus (on the NAS)
        dev-lxc = mkHost [
          ./hosts/dev-lxc/default.nix
          ./hosts/dev-lxc/python.nix
          ./hosts/dev-lxc/scratch-cleanup.nix
          ./optional/lxc-container.nix
        ];

        # MindRoom lab and runtime LXC container for Incus (on pc)
        mindroom = mkHost [
          ragenix.nixosModules.default
          ./hosts/mindroom/default.nix
          ./optional/lxc-container.nix
        ];

        # Docker-focused LXC container for Incus
        docker-lxc = mkHost [
          ./hosts/docker-lxc/default.nix
        ];

        # Nix cache server LXC for Incus - builds and caches NixOS configurations
        nix-cache = mkHost [
          ./hosts/nix-cache/default.nix
        ];

        # Vultr Seattle VPS (x86_64) - US-West LiveKit SFU for MindRoom
        sfu-us = mkHost [
          ragenix.nixosModules.default
          disko.nixosModules.disko
          ./hosts/sfu-us/disko.nix
          ./hosts/sfu-us/default.nix
          ./hosts/sfu-us/hardware-configuration.nix
        ];

        # Minimal first-stage config for nixos-anywhere on the Vultr sfu-us VPS.
        sfu-us-bootstrap = lib.nixosSystem {
          system = "x86_64-linux";
          modules = [
            disko.nixosModules.disko
            ./hosts/sfu-us/disko.nix
            ./hosts/sfu-us/networking.nix
            ./hosts/sfu-us/hardware-configuration.nix
            ./hosts/hetzner/bootstrap.nix
            { networking.hostName = lib.mkForce "sfu-us"; }
          ];
        };

        # Hetzner Cloud VPS (ARM) - Tuwunel Matrix homeserver for MindRoom
        hetzner-matrix = mkHostArm [
          ragenix.nixosModules.default
          disko.nixosModules.disko
          mindroom-sygnal.nixosModules.default
          livekit-sfu-router.nixosModules.default
          ./hosts/hetzner-matrix/disko.nix
          ./hosts/hetzner-matrix/default.nix
          ./hosts/hetzner-matrix/hardware-configuration.nix
        ];

        # Minimal first-stage config for nixos-anywhere in rescue mode.
        # Use with: deploy.py ... --bootstrap hetzner-bootstrap
        hetzner-bootstrap = lib.nixosSystem {
          system = "aarch64-linux";
          modules = [
            disko.nixosModules.disko
            ./hosts/hetzner-matrix/disko.nix
            ./hosts/hetzner-matrix/networking.nix
            ./hosts/hetzner-matrix/hardware-configuration.nix
            ./hosts/hetzner/bootstrap.nix
          ];
        };

        # Hetzner Cloud VPS (ARM) - minimal Docker Compose host for websites
        hetzner = mkHostArm [
          disko.nixosModules.disko
          ./hosts/hetzner/disko.nix
          ./hosts/hetzner/default.nix
          ./hosts/hetzner/hardware-configuration.nix
        ];

        # Hetzner Cloud VPS (x86_64) - K3s control plane for MindRoom SaaS.
        # mkHost so it gets the common stack (tailscale, comin, user,
        # packages) like every other host.
        hetzner-saas = mkHost [
          disko.nixosModules.disko
          ./hosts/hetzner-saas/disko.nix
          ./hosts/hetzner-saas/default.nix
          ./hosts/hetzner-saas/hardware-configuration.nix
        ];

        # Minimal first-stage config for nixos-anywhere in rescue mode.
        hetzner-saas-bootstrap = lib.nixosSystem {
          system = "x86_64-linux";
          modules = [
            disko.nixosModules.disko
            ./hosts/hetzner-saas/disko.nix
            ./hosts/hetzner-saas/networking.nix
            ./hosts/hetzner-saas/hardware-configuration.nix
            ./hosts/hetzner/bootstrap.nix
          ];
        };

        hetzner-saas-worker-1 = mkHost [
          disko.nixosModules.disko
          ./hosts/hetzner-saas-worker-1/disko.nix
          ./hosts/hetzner-saas-worker-1/default.nix
          ./hosts/hetzner-saas-worker-1/hardware-configuration.nix
        ];

        # Minimal first-stage config for nixos-anywhere in rescue mode.
        hetzner-saas-worker-1-bootstrap = lib.nixosSystem {
          system = "x86_64-linux";
          modules = [
            disko.nixosModules.disko
            ./hosts/hetzner-saas-worker-1/disko.nix
            ./hosts/hetzner-saas-worker-1/networking.nix
            ./hosts/hetzner-saas-worker-1/hardware-configuration.nix
            ./hosts/hetzner/bootstrap.nix
            { networking.hostName = lib.mkForce "hetzner-saas-worker-1"; }
          ];
        };

        # Paul's Wyse 5070 - gateway to home services via Tailscale
        paul-wyse = mkHost [
          disko.nixosModules.disko
          ./hosts/paul-wyse/disko.nix
          ./hosts/paul-wyse/default.nix
          ./hosts/paul-wyse/hardware-configuration.nix
        ];

        # Incus VM version of paul-wyse for testing
        paul-wyse-incus = mkHost [
          disko.nixosModules.disko
          ./hosts/paul-wyse/disko.nix
          ./hosts/paul-wyse/default.nix
          ./hosts/paul-wyse/incus-overrides.nix
        ];

        # Raspberry Pi 4 - uses nixos-raspberrypi for hardware + ZFS on SSD
        pi4 = mkPi nixos-raspberrypi.nixosModules.raspberry-pi-4.base [
          disko.nixosModules.disko
          zfs-unlock.nixosModules.client
          ./hosts/pi4/disko.nix
          ./hosts/pi4/default.nix
          ./hosts/pi4/hardware-configuration.nix
        ];

        # Raspberry Pi 3 - simple SD card setup with WiFi
        pi3 = mkPi nixos-raspberrypi.nixosModules.raspberry-pi-3.base [
          ./hosts/pi3/default.nix
          ./hosts/pi3/hardware-configuration.nix
        ];

        # Bootstrap SD images - minimal bootable images with WiFi + SSH
        pi3-bootstrap = mkPiInstaller nixos-raspberrypi.nixosModules.raspberry-pi-3.base [
          ./installers/pi-bootstrap.nix
        ];

        pi4-bootstrap = mkPiInstaller nixos-raspberrypi.nixosModules.raspberry-pi-4.base [
          ./installers/pi-bootstrap.nix
        ];

        installer = lib.nixosSystem {
          inherit system;
          modules = [
            (import (nixpkgs + "/nixos/modules/installer/cd-dvd/installation-cd-minimal.nix"))
            ./installers/iso.nix
          ];
        };

        installer-mac = lib.nixosSystem {
          inherit system;
          modules = [
            (import (nixpkgs + "/nixos/modules/installer/cd-dvd/installation-cd-minimal.nix"))
            nixos-hardware.nixosModules.apple-t2
            ./installers/iso-mac.nix
          ];
        };

        # Paul's Wyse 5070 installer ISO - boots with install script
        paul-wyse-installer = lib.nixosSystem {
          inherit system;
          modules = [
            ./installers/paul-wyse-installer.nix
          ];
        };
      };

      diskoConfigurations = {
        nuc = (import ./hosts/nuc/disko.nix) { inherit lib; };
        hp = (import ./hosts/hp/disko.nix) { inherit lib; };
        macbook-air-intel = (import ./hosts/macbook-air-intel/disko.nix) { inherit lib; };
        nas = (import ./hosts/nas/disko.nix) { inherit lib; };
        dev-vm = (import ./hosts/dev-vm/disko.nix) { inherit lib; };
        hetzner = (import ./hosts/hetzner/disko.nix) { inherit lib; };
        hetzner-matrix = (import ./hosts/hetzner-matrix/disko.nix) { inherit lib; };
        sfu-us = (import ./hosts/sfu-us/disko.nix) { inherit lib; };
        paul-wyse = (import ./hosts/paul-wyse/disko.nix) { inherit lib; };
      };

      checks.${system}.nas-disko-safety = import ./hosts/nas/disko-safety-test.nix {
        inherit pkgs;
        nasDiskoDevice = self.diskoConfigurations.nas.disko.devices.disk.main.device;
        nasDiskoScript = self.nixosConfigurations.nas.config.system.build.diskoScript;
      };

    };
}
