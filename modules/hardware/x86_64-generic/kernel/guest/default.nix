# SPDX-FileCopyrightText: 2022-2026 TII (SSRC) and the Ghaf contributors
# SPDX-License-Identifier: Apache-2.0
{
  config,
  lib,
  pkgs,
  ...
}:
let

  buildKernel = import ../kernel-config-builder.nix { inherit config pkgs lib; };
  config_baseline = ./configs/ghaf_guest_hardened_baseline-x86;
  guest_hardened_kernel = buildKernel {
    inherit config_baseline;
    host_build = false;
  };

  cfg = config.ghaf.guest.kernel.hardening;
  ephemeral = config.ghaf.guest.kernel.ephemeral.enable;
  baseKernelPackages =
    if ephemeral then
      pkgs.linuxPackagesFor (
        (pkgs.linuxPackages_latest.kernel.override {
          defconfig = "allnoconfig";
          enableCommonConfig = false;
          autoModules = false;
          structuredExtraConfig = import ./configs/ephemeral.nix { inherit lib; };
          features = {
            efiBootStub = false;
            ia32Emulation = false;
            netfilterRPFilter = false;
          };
        }).overrideAttrs
          (old: {
            # nixpkgs removes per-module certificates even when modules.order is empty.
            postInstall = lib.replaceStrings [ "xargs -d'\\n' rm" ] [ "xargs -r -d'\\n' rm" ] old.postInstall;
          })
      )
    else if cfg.enable then
      pkgs.linuxPackagesFor guest_hardened_kernel
    else
      pkgs.linuxPackages_latest;
  needsKernelBootAlias =
    (config.microvm.hypervisor or null) == "crosvm"
    && lib.versionAtLeast baseKernelPackages.kernel.version "7.2";
  kernelPackages =
    if needsKernelBootAlias then
      baseKernelPackages.extend (
        _final: prev: {
          # Linux 7.2 installs rebuilt x86 kernels as vmlinuz while nixpkgs
          # still advertises bzImage as the kernel target. Keep that declared
          # target usable instead of overriding the bootloader globally.
          kernel = prev.kernel.overrideAttrs (oldAttrs: {
            postInstall = (oldAttrs.postInstall or "") + ''
              if [ -e "$out/vmlinuz" ] && [ ! -e "$out/${prev.kernel.target}" ]; then
                ln -s vmlinuz "$out/${prev.kernel.target}"
              fi
            '';
          });
        }
      )
    else
      baseKernelPackages;
  isCrosvm = (config.microvm.hypervisor or null) == "crosvm";
in
{
  options.ghaf.guest.kernel.ephemeral.enable =
    lib.mkEnableOption "a minimal x86 kernel for disposable crosvm application guests";

  options.ghaf.guest.kernel.hardening = {
    enable = lib.mkOption {
      description = "Enable Ghaf Guest hardening feature";
      type = lib.types.bool;
      default = false;
    };

    graphics.enable = lib.mkOption {
      description = "Enable support for Graphics in the Ghaf Guest";
      type = lib.types.bool;
      default = false;
    };
  };

  config = lib.mkIf pkgs.stdenv.hostPlatform.isx86_64 {
    console.enable = lib.mkIf ephemeral false;

    boot = {
      inherit kernelPackages;

      initrd.systemd.package = lib.mkIf ephemeral (
        pkgs.systemdMinimal.override { withLibseccomp = true; }
      );
      # Immutable guest stores need neither filesystem repair nor volume tooling.
      initrd.systemd.initrdBin = lib.mkIf ephemeral (
        lib.mkForce [
          pkgs.coreutils
          pkgs.bashNonInteractive
          config.boot.initrd.systemd.package
          config.boot.initrd.systemd.package.kmod
        ]
      );
      initrd.services.lvm.enable = lib.mkIf ephemeral false;
      initrd.systemd.dbus.enable = lib.mkIf ephemeral false;
      initrd.systemd.suppressedUnits = lib.mkIf ephemeral [ "systemd-bsod.service" ];
      initrd.systemd.suppressedStorePaths = lib.mkIf ephemeral [
        "${config.boot.initrd.systemd.package}/lib/systemd/systemd-bsod"
      ];
      # All disposable guest drivers are built in; skip generic hardware probing.
      initrd.includeDefaultModules = lib.mkIf ephemeral false;
      initrd.availableKernelModules = lib.mkIf ephemeral (lib.mkForce [ ]);
      initrd.kernelModules = lib.mkIf ephemeral (lib.mkForce [ ]);
      kernelModules = lib.mkIf ephemeral (lib.mkForce [ ]);

      # Keep the initrd's early mounts from hitting systemd's mount rate limit.
      initrd.systemd.managerEnvironment = lib.mkIf isCrosvm {
        SYSTEMD_DEFAULT_MOUNT_RATE_LIMIT_BURST = "50";
      };

      # General-purpose guests share one kernel build.
      kernelPatches =
        if ephemeral then
          lib.mkForce [ ]
        else
          (
            [
              # Inert unless pm_test selects GPU-only mode.
              {
                name = "kernel-pm-test-gpu-suspend";
                patch = ./patches/kernel-pm-test-gpu-suspend.patch;
              }
              # https://github.com/troglobit/smcroute?tab=readme-ov-file#linux-requirements
              {
                name = "multicast-routing-config";
                patch = null;
                structuredExtraConfig = with lib.kernel; {
                  IP_MULTICAST = yes;
                  IP_MROUTE = yes;
                  IP_PIMSM_V1 = yes;
                  IP_PIMSM_V2 = yes;
                  IP_MROUTE_MULTIPLE_TABLES = yes;
                };
              }
            ]
            ++ lib.optionals isCrosvm [
              # Crosvm's virtual IOMMU must be available before PCI enumeration.  Loading
              # it as a module lets passthrough drivers race ahead of the IOMMU supplier;
              # the late registration then leaves those devices without an IOMMU group and
              # DMA-backed drivers cannot probe reliably.
              {
                name = "crosvm-virtio-iommu-builtin";
                patch = null;
                structuredExtraConfig = with lib.kernel; {
                  VIRTIO = yes;
                  VIRTIO_PCI = yes;
                  VIRTIO_IOMMU = yes;
                };
              }
              # Probing serial port IRQs finds nothing on crosvm and costs ~1s per boot.
              {
                name = "crosvm-serial-no-irq-probe";
                patch = null;
                structuredExtraConfig.SERIAL_8250_DETECT_IRQ = lib.kernel.no;
              }
              {
                name = "goldfish-battery";
                patch = null;
                structuredExtraConfig = {
                  GOLDFISH = lib.kernel.yes;
                  BATTERY_GOLDFISH = lib.kernel.module;
                };
              }
            ]
          );
    };
  };
}
