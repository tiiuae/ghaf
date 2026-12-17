# SPDX-FileCopyrightText: 2022-2026 TII (SSRC) and the Ghaf contributors
# SPDX-License-Identifier: Apache-2.0
{
  slot,
  root,
  capacityMiB,
  homeMiB,
  cacheSettings,
}:
{
  config,
  lib,
  pkgs,
  ...
}:
let
  base = pkgs.closureInfo { rootPaths = [ config.system.build.toplevel ]; };
in
{
  assertions = [
    {
      assertion =
        !config.ghaf.storagevm.encryption.enable && !config.ghaf.virtualization.microvm.tpm.emulated.enable;
      message = "Runtime AppVM provisioning supports ext4 slot disks without per-guest TPM state.";
    }
  ];
  ghaf = {
    nix.enable = true;
    givc.appvm.applications = [
      {
        name = "runtime-app";
        command = "/run/current-system/sw/bin/ghaf-runtime-launch";
        args = [ ];
      }
    ];
    storagevm = {
      directories = [ "/nix/var/nix" ];
      maximumSize = homeMiB;
    };
  };
  fileSystems = {
    # The verity host generates its GIVC CA in tmpfs on each boot.
    "/etc/givc/ca-cert.pem" = {
      device = "/run/ghaf-runtime-request/ca-cert.pem";
      fsType = "none";
      options = [
        "bind"
        "ro"
      ];
      depends = [
        "/run/ghaf-runtime-request"
        "/etc/givc"
      ];
    };
    # Override the common pmem store lowerdir to add the installed app snapshot.
    "/nix/store".overlay.lowerdir = lib.mkOverride 40 [
      "/nix/.ro-store"
      "/nix/.rw-store/app-lower"
    ];
  };
  # Select a completed snapshot before mount. The installer never edits a live lower layer.
  boot.initrd.systemd.services.rw-sysroot-nix-store.preStart = ''
    cd /sysroot/nix/.rw-store
    ${pkgs.coreutils}/bin/mkdir -p empty-app-store
    layer=empty-app-store
    if test -d app-base/store; then layer=app-base/store; fi
    ${pkgs.coreutils}/bin/ln -sfnT "$layer" app-lower
  '';
  nix.settings = cacheSettings // {
    max-jobs = 0;
    builders = lib.mkForce "";
    require-sigs = true;
  };
  microvm = {
    registerClosure = false;
    # The signed host stores this image on compressed EROFS, which rejects O_DIRECT.
    storeDiskDirect = false;
    writableStoreOverlay = "/nix/.rw-store";
    kernelParams = [ "ghafRuntimeRegistration=${base}/registration" ];
    volumes = [
      {
        image = "/persist/storagevm/img/${slot}-store.img";
        mountPoint = "/nix/.rw-store";
        size = capacityMiB;
      }
    ];
    shares = [
      {
        tag = "runtime-request";
        source = "${root}/requests/${slot}";
        mountPoint = "/run/ghaf-runtime-request";
        proto = "virtiofs";
        readOnly = true;
        cache = "never";
      }
      {
        tag = "runtime-response";
        source = "${root}/responses/${slot}";
        mountPoint = "/run/ghaf-runtime-response";
        proto = "virtiofs";
        cache = "never";
      }
    ];
  };
  systemd.services = {
    ghaf-runtime-register = {
      wantedBy = [ "multi-user.target" ];
      unitConfig.RequiresMountsFor = [
        "/nix/var/nix"
        "/nix/store"
      ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        param=$(${pkgs.gnugrep}/bin/grep -o 'ghafRuntimeRegistration=[^ ]*' /proc/cmdline)
        exec ${config.nix.package}/bin/nix-store --load-db < "''${param#*=}"
      '';
    };
    ghaf-runtime-install = {
      wantedBy = [ "multi-user.target" ];
      requires = [ "ghaf-runtime-register.service" ];
      wants = [ "network-online.target" ];
      after = [
        "ghaf-runtime-register.service"
        "network-online.target"
      ];
      unitConfig = {
        ConditionPathExists = "/run/ghaf-runtime-request/pending";
        RequiresMountsFor = [
          "/run/ghaf-runtime-request"
          "/run/ghaf-runtime-response"
          "/nix/var/nix"
        ];
      };
      serviceConfig = {
        Type = "simple";
        Restart = "on-failure";
        ExecStart = "${pkgs.ghaf-runtime-appvm}/bin/ghaf-runtime-guest-install --pending";
      };
    };
  };
  environment.systemPackages = [ pkgs.ghaf-runtime-appvm ];
}
