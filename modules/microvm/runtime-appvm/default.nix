# SPDX-FileCopyrightText: 2022-2026 TII (SSRC) and the Ghaf contributors
# SPDX-License-Identifier: Apache-2.0
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.ghaf.virtualization.microvm.runtimeAppvm;
  hostName = config.networking.hostName;
  names = map (i: "rtapp-${toString i}") (lib.range 1 cfg.slotCount);
  # Reserve a violet palette for runtime VMs. Keep colours stable as the pool grows.
  slotColors = lib.listToAttrs (
    lib.imap0 (
      i: name:
      let
        # A step coprime to 99 spreads adjacent slots over the full range.
        shade = lib.mod (i * 43) 99;
      in
      lib.nameValuePair name "#${lib.toHexString (117 + shade)}${lib.toHexString (57 + shade)}DF"
    ) names
  );
  slots = map (name: "${name}-vm") names;
  root = "/persist/runtime-appvm";
  capacityMiB = 8192;
  homeMiB = 2048;
  onLaptop = config.ghaf.profiles.laptop-x86.enable or false;
  onOrin = config.ghaf.profiles.orin.enable or false;
  mkAppVm =
    if onLaptop then config.ghaf.profiles.laptop-x86.mkAppVm else config.ghaf.profiles.orin.mkAppVm;
  guestConfig = slot: config.microvm.vms.${slot}.evaluatedConfig.config;
  baseInventory =
    slot:
    pkgs.buildPackages.runCommand "runtime-appvm-${slot}-inventory"
      {
        __structuredAttrs = true;
        exportReferencesGraph.closure = [ (guestConfig slot).system.build.toplevel ];
        unsafeDiscardReferences.out = true;
      }
      ''
        mkdir "$out"
        ${pkgs.buildPackages.ghaf-runtime-appvm}/bin/ghaf-runtime-base-inventory "$NIX_ATTRS_JSON_FILE" "$out"
      '';
  baseManifest = pkgs.writeText "runtime-appvm-bases.json" (
    builtins.toJSON (
      lib.genAttrs slots (
        slot:
        let
          vm = (guestConfig slot).microvm;
          prefix = "/nix/store:paths=";
        in
        if vm.storeOnDisk then
          { erofs = vm.storeDisk; }
        else
          {
            pmem = lib.removePrefix prefix (
              lib.findFirst (lib.hasPrefix prefix) (throw "Missing pmem-ext2 store allowlist for ${slot}")
                vm.crosvm.extraArgs
            );
          }
      )
    )
  );
  mkVm = name: {
    enable = true;
    autostart = false;
    evaluatedConfig = mkAppVm {
      inherit name;
      readOnlyCommon = true;
      # Start with up to 1.5 GiB and let the host reclaim idle pages down to 768 MiB.
      mem = 768;
      balloonRatio = 1;
      vcpu = 2;
      borderColor = slotColors.${name};
      ghafAudio.enable = onLaptop;
    };
    extensions = [
      (import ./guest.nix {
        inherit
          root
          capacityMiB
          homeMiB
          ;
        slot = "${name}-vm";
        cacheSettings = lib.getAttrs [ "substituters" "trusted-public-keys" ] config.nix.settings;
      })
    ];
  };
in
{
  options.ghaf = {
    virtualization.microvm.runtimeAppvm = {
      enable = lib.mkEnableOption "on-demand runtime application VMs";
      catalogUrl = lib.mkOption {
        type = lib.types.nullOr (lib.types.strMatching "https://[^[:space:]]+");
        default = null;
        description = "Trusted HTTPS application catalog refreshed on the host. The image includes an offline catalog.";
      };
      slotCount = lib.mkOption {
        # tap-rtapp-99-vm fits Linux's 15-character interface name limit.
        type = lib.types.ints.between 1 99;
        default = 8;
        description = ''
          Number of on-demand AppVM slots available for installed applications.
          Apps assigned to retired slots stay unavailable until their slot is restored or the app is uninstalled.
        '';
      };
    };
    # IPs and vsock CIDs follow appHosts order. Append slots in numeric order so
    # adding rtapp-10 leaves existing slot addresses and certificates valid.
    common.appHosts = lib.mkOption {
      apply =
        hosts:
        if cfg.enable then lib.subtractLists slots hosts ++ lib.intersectLists hosts slots else hosts;
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion =
          (onLaptop || onOrin)
          && config.ghaf.hardware.passthrough.deviceManager.backend == "ghaf-device-manager";
        message = "Runtime application VMs require the laptop-x86 or Orin profile with ghaf-device-manager.";
      }
      {
        assertion = lib.length config.ghaf.common.appHosts <= 154;
        message = "AppVMs must fit the Ghaf IPv4 address range .101 through .254.";
      }
      {
        assertion =
          config.ghaf.givc.enableTls && config.ghaf.virtualization.vmConfig.defaultAppVmVmm == "crosvm";
        message = "Runtime application VMs require GIVC TLS and crosvm.";
      }
    ];
    ghaf = {
      virtualization = {
        microvm.appvm.vms = lib.genAttrs names mkVm;
        microvm-host.sharedVmDirectory.vms = slots;
        vmConfig.sysvms.adminvm.extraModules = [
          ({ config, ... }: {
            microvm.shares = [
              {
                tag = "runtime-issuer";
                source = "${root}/trust";
                mountPoint = "/run/ghaf-runtime-trust";
                proto = "virtiofs";
                readOnly = true;
                cache = "never";
              }
            ];
            givc.admin.tls.caCertPath = "/run/ghaf-runtime-ca.pem";
            ghaf.logging.journalServer.tls = {
              caFile = "/run/ghaf-runtime-ca.pem";
              pinnedCertificates = lib.genAttrs slots (slot: "/run/ghaf-runtime-trust/${slot}/leaf.der");
            };
            systemd.services = {
              ghaf-runtime-ca = {
                unitConfig.RequiresMountsFor = [
                  "/etc/givc"
                  "/run/ghaf-runtime-trust"
                ];
                serviceConfig = {
                  Type = "oneshot";
                  RemainAfterExit = true;
                };
                script = ''
                  cat /etc/givc/ca-cert.pem /run/ghaf-runtime-trust/ca-cert.pem > /run/ghaf-runtime-ca.pem.new
                  mv -T /run/ghaf-runtime-ca.pem.new /run/ghaf-runtime-ca.pem
                '';
              };
              ghaf-journal-receiver = lib.mkIf config.ghaf.logging.journalServer.enable {
                requires = [ "ghaf-runtime-ca.service" ];
                after = [ "ghaf-runtime-ca.service" ];
              };
              givc-admin = {
                requires = [ "ghaf-runtime-ca.service" ];
                after = [ "ghaf-runtime-ca.service" ];
                environment.GIVC_PINNED_PEERS = lib.concatStringsSep " " slots;
                environment.GIVC_RUNTIME_HOST = hostName;
              };
            };
          })
        ];

      };
      givc.accessControl.adminRules = [
        {
          from = [ config.networking.hostName ];
          to = slots;
          permittedRequests = [ "StartApplication" ];
        }
      ];

    };

    # Each new installation receives its own client key, issued only for a reserved slot.
    givc.tls.agents = lib.mkForce (
      lib.mapAttrsToList (name: host: {
        inherit name;
        addr = host.ipv4;
      }) (removeAttrs config.ghaf.networking.hosts slots)
    );
    environment = {
      systemPackages = [
        pkgs.ghaf-runtime-slot
        pkgs.ghaf-runtime-appvm
        pkgs.givc-cli
      ];
      etc =
        (lib.listToAttrs (
          map (
            slot: lib.nameValuePair "ghaf/runtime-appvm/bases/${slot}" { source = baseInventory slot; }
          ) slots
        ))
        // {
          "ghaf/runtime-appvm/base-revision".text = "${baseManifest}\n";
          "ghaf/runtime-appvm/config.json".text = builtins.toJSON {
            inherit slots;
            slotAddresses = lib.genAttrs slots (slot: config.ghaf.networking.hosts.${slot}.ipv4);
            homeSizeMiB = homeMiB;
            perSlotInventory = true;
            useOnlineCatalog = cfg.catalogUrl != null;
            system = pkgs.stdenv.hostPlatform.system;
            guestCapacityBytes = capacityMiB * 1024 * 1024;
            givcArgs = lib.filter (arg: arg != "") (
              lib.splitString " " (lib.replaceStrings [ "/run/givc/" ] [ "/etc/givc/" ] config.ghaf.givc.cliArgs)
            );
          };
        };
    };
    systemd = {
      mounts = map (slot: {
        what = "tmpfs";
        where = "${root}/responses/${slot}";
        type = "tmpfs";
        options = "size=1M,nr_inodes=64,mode=0700,nodev,nosuid,noexec";
        requiredBy = [ "microvm-virtiofsd@${slot}.service" ];
        before = [ "microvm-virtiofsd@${slot}.service" ];
        partOf = [ "microvm@${slot}.service" ];
      }) slots;
      services = {
        ghaf-runtime-issuer = {
          unitConfig.RequiresMountsFor = [ root ];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            ExecStart = "${lib.getExe pkgs.ghaf-runtime-slot} issuer";
          };
        };
        "microvm-virtiofsd@admin-vm" = {
          requires = [ "ghaf-runtime-issuer.service" ];
          after = [ "ghaf-runtime-issuer.service" ];
        };
      }
      // lib.mergeAttrsList (
        map (slot: {
          "microvm@${slot}" = {
            unitConfig.ConditionPathExists = "${root}/enabled/${slot}";
            requires = [ "vsockproxy-${slot}.service" ];
            after = [ "givc-key-setup.service" ];
          };
          "vsockproxy-${slot}" = {
            wantedBy = lib.mkForce [ ];
            partOf = [ "microvm@${slot}.service" ];
            unitConfig.ConditionPathExists = "${root}/enabled/${slot}";
          };
        }) slots
      );
    };
  };
}
