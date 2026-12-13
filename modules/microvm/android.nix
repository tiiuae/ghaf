# SPDX-FileCopyrightText: 2026 TII (SSRC) and the Ghaf contributors
# SPDX-License-Identifier: Apache-2.0
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.ghaf.virtualization.microvm.android;
  vms = config.ghaf.virtualization.microvm;
  port = "56520";
  release =
    config.ghaf.profiles.release.enable
    || (config.ghaf.secureUpdate.enable or false)
    || !config.ghaf.profiles.debug.enable
    || cfg.releaseImage != null
    || cfg.releasePublicKey != null;
  hasRelease = cfg.releaseImage != null && cfg.releasePublicKey != null;
  managed = config.ghaf.givc.enable && config.ghaf.givc.enableTls;
  admin = lib.head config.ghaf.givc.adminConfig.addresses;
  control = "+${runner}/bin/ghaf-android-ctl /etc/givc";
  desktop = pkgs.writeShellApplication {
    name = "ghaf-android";
    runtimeInputs = [
      pkgs.android-tools
      pkgs.scrcpy
      pkgs.coreutils
    ];
    text = ''
      # Isolate the Android debug connection from the user's default adb server.
      runtime=$(mktemp -d "$XDG_RUNTIME_DIR/ghaf-android.XXXXXX")
      export ADB_SERVER_SOCKET="localfilesystem:$runtime/adb"
      trap 'adb kill-server || true; rm -f "$runtime/adb"; rmdir "$runtime"' EXIT
      device=vsock:2:${port}
      adb connect "$device"
      export SDL_VIDEO_DRIVER=wayland SDL_AUDIO_DRIVER=pulseaudio
      ${lib.optionalString (!vms.audiovm.enable) ''
        export PULSE_SERVER="unix:$XDG_RUNTIME_DIR/pulse/native"
      ''}
      scrcpy --serial="$device" --window-title=Android --window-height=674 \
        --hwdec=disabled --max-fps=30 --require-audio --no-clipboard-autosync
    '';
  };
  base = pkgs.buildPackages.callPackage ../../packages/cuttlefish {
    isX86 = pkgs.stdenv.hostPlatform.isx86_64;
  };
  runner =
    if !release then
      base
    else if !hasRelease then
      throw "Android release requires both releaseImage and releasePublicKey."
    else
      pkgs.buildPackages.callPackage ../../packages/cuttlefish/release {
        inherit base;
        image = cfg.releaseImage;
        publicKey = cfg.releasePublicKey;
      };
in
{
  options.ghaf.virtualization.microvm.android = {
    enable = lib.mkEnableOption "the Android Cuttlefish guest";
    releaseImage = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = ''
        Signed directory from ghaf-android-sign (Orin) or ghaf-android-sign-x86_64.
        Required on non-debug hosts and secure A/B targets.
      '';
    };
    releasePublicKey = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = "Independently provisioned RSA-4096 release public key in PEM format.";
    };
    mem = lib.mkOption {
      type = lib.types.ints.positive;
      default = 4096;
      description = "Android guest memory in MiB.";
    };
    vcpu = lib.mkOption {
      type = lib.types.ints.positive;
      default = 4;
      description = "Number of Android guest CPUs.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion =
          pkgs.stdenv.hostPlatform.isx86_64
          || (pkgs.stdenv.hostPlatform.isAarch64 && config.ghaf.hardware.nvidia.orin.crosvm.enable);
        message = "The Android guest requires an x86_64 or Orin crosvm host.";
      }
      {
        assertion = !release || hasRelease;
        message = "Android release requires both releaseImage and releasePublicKey.";
      }
      {
        assertion = !release || managed;
        message = "Android release requires GIVC with mutual TLS.";
      }
    ];

    microvm.vms.android-vm.evaluatedConfig = {
      external.powerOffOnSuspend = true;
      config = {
        microvm = {
          inherit (cfg) mem vcpu;
          declaredRunner = runner;
          hypervisor = "crosvm";
          shares = [ ];
        };
        system.build.toplevel = runner;
      };
    };

    ghaf.virtualization.microvm.guivm.applications = lib.optional (vms.guivm.enable && !release) {
      name = "ghaf-android";
      desktopName = "Android";
      description = "Open the Android debug guest";
      icon = "scrcpy";
      packages = [ pkgs.scrcpy ];
      categories = [ "System" ];
      exec = lib.getExe desktop;
    };

    givc.tls.agents = lib.mkIf managed [
      {
        name = "android-vm";
        protocol = "vsock";
        addr = "2";
        port = "56521";
      }
    ];
    givc.host.capabilities.vmServices.appVms = lib.mkIf managed [ "microvm@android-vm.service" ];
    ghaf.givc.accessControl.adminRules = lib.mkIf (managed && vms.guivm.enable) [
      {
        from = [ "gui-vm" ];
        to = [ "android-vm" ];
        permittedRequests = [
          "StartApplication"
          "GetUnitStatus"
        ];
      }
    ];

    systemd.services."microvm@android-vm" = {
      # A failed slot install must not start a stale runner from /var/lib.
      requires = lib.optional release "install-microvm-android-vm.service";
      after = lib.optional managed "givc-key-setup.service";
      unitConfig.RequiresMountsFor = "/persist/storagevm/img";
      environment = {
        ANDROID_MEMORY_MB = toString cfg.mem;
        ANDROID_CPUS = toString cfg.vcpu;
      }
      // lib.optionalAttrs managed {
        ANDROID_ADMIN_CID = toString config.ghaf.networking.hosts.admin-vm.cid;
        ANDROID_GIVC_IMAGE = "${config.givc.tls.storagePath}/android-vm.img";
        ANDROID_DEBUGFS = "${pkgs.e2fsprogs}/bin/debugfs";
      }
      // lib.optionalAttrs (vms.guivm.enable && !release) {
        ANDROID_GUI_CID = toString config.ghaf.networking.hosts.gui-vm.cid;
        ANDROID_GUI_PORT = port;
      };
      serviceConfig = {
        Slice = "system-appvms-android.slice";
        TimeoutStartSec = 600;
        ExecStartPost = lib.mkIf managed [ "${control} register ${admin.addr}:${admin.port}" ];
        ExecStop = lib.mkIf managed [
          ""
          "${control} shutdown"
        ];
        TimeoutStopSec = 60;
        # The runner uses private mounts and a loopback-only network namespace.
        RestrictNamespaces = [
          ""
          "user mnt net"
        ];
      };
    };
  };
}
