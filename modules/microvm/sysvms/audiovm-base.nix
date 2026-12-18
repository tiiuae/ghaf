# SPDX-FileCopyrightText: 2022-2026 TII (SSRC) and the Ghaf contributors
# SPDX-License-Identifier: Apache-2.0
#
# Audio VM Base Module
#
# This module contains the core Audio VM configuration and can be composed using extendModules.
# It takes globalConfig and hostConfig via specialArgs for configuration.
#
# Usage in profiles:
#   lib.nixosSystem {
#     modules = [ inputs.self.nixosModules.audiovm-base ];
#     specialArgs = { inherit globalConfig hostConfig; };
#   }
#
# Then extend with:
#   base.extendModules { modules = [ ... ]; }
#
{
  config,
  lib,
  pkgs,
  inputs,
  globalConfig,
  hostConfig,
  ...
}:
let
  vmName = "audio-vm";
  audioEnabled = lib.ghaf.features.isEnabledFor globalConfig "audio" vmName;
  bluetoothEnabled = lib.ghaf.features.isEnabledFor globalConfig "bluetooth" vmName;
  ledProxyEnabled = lib.ghaf.features.isEnabledFor globalConfig "ledProxy" vmName;
  powerManagerEnabled = lib.ghaf.features.isEnabledFor globalConfig "power-manager" vmName;
  performanceEnabled = lib.ghaf.features.isEnabledFor globalConfig "performance" vmName;
  timezoneEnabled = lib.ghaf.features.isEnabledFor globalConfig "timezone" vmName;
  isCrosvm = config.microvm.hypervisor == "crosvm";
in
{
  _file = ./audiovm-base.nix;

  imports = [
    inputs.preservation.nixosModules.preservation
    inputs.self.nixosModules.givc
    inputs.self.nixosModules.hardware-x86_64-guest-kernel
    inputs.self.nixosModules.vm-modules
    inputs.self.nixosModules.profiles
  ];

  ghaf = {
    # Profiles - from globalConfig
    profiles.debug.enable = lib.mkDefault (globalConfig.debug.enable or false);
    profiles.release.enable = lib.mkDefault (globalConfig.release.enable or false);

    nix.enable = lib.mkDefault (globalConfig.nix.enable or false);
    development = {
      debug.tools.enable = lib.mkDefault (globalConfig.development.debug.tools.enable or false);
    };

    users.proxyUser = {
      enable = true;
      extraGroups = [
        "audio"
        "pipewire"
      ]
      ++ lib.optional bluetoothEnabled "bluetooth";
    };

    # System
    type = "system-vm";
    firewall.restrictOutput = lib.mkDefault true;

    systemd = {
      enable = true;
      withName = "audiovm-systemd";
      withLocaled = true;
      withAudio = lib.mkDefault audioEnabled;
      withBluetooth = lib.mkDefault bluetoothEnabled;
      withNss = true;
      withPolkit = true;
      withResolved = true;
      withTimesyncd = true;
      withDebug = globalConfig.debug.enable or false;
      withHardenedConfigs = true;
    };

    givc.audiovm.enable = true;

    # Enable dynamic hostname export for VMs
    identity.vmHostNameExport.enable = true;

    # Storage - from globalConfig
    storagevm = {
      enable = true;
      name = vmName;
      encryption.enable = globalConfig.storage.encryption.enable or false;
    };

    # Networking
    virtualization.microvm = {
      swap.enable = true;

      vm-networking = {
        enable = true;
        inherit vmName;
      };

      tpm.passthrough = {
        # TPM passthrough is only supported on x86_64
        enable =
          (globalConfig.storage.encryption.enable or false)
          && ((globalConfig.platform.hostSystem or "") == "x86_64-linux");
        rootNVIndex = "0x81702000"; # TPM2 NV index for audio-vm LUKS key
      };

      tpm.emulated = {
        # Use emulated TPM for non-x86_64 systems when encryption is enabled
        enable =
          (globalConfig.storage.encryption.enable or false)
          && ((globalConfig.platform.hostSystem or "") != "x86_64-linux");
        name = vmName;
      };
    };

    # Services
    services = {
      audio = {
        enable = lib.mkDefault audioEnabled;
        role = "server";
        server.pipewireForwarding.enable = true;
      };

      firmware.enable = true;

      power-manager = {
        enable = lib.mkDefault powerManagerEnabled;
        vm = {
          enable = true;
          pciSuspendServices =
            lib.optional audioEnabled "pipewire.socket"
            ++ lib.optional audioEnabled "pipewire.service"
            ++ lib.optional bluetoothEnabled "bluetooth.service";
        };
      };
      led-proxy = {
        enable = lib.mkDefault ledProxyEnabled;
        client = {
          enable = lib.mkDefault true;
          leds = [
            "micmute"
            "mute"
          ];
        };
      };

      performance = {
        enable = lib.mkDefault performanceEnabled;
        audio.enable = true;
      };

      timezone.enable = lib.mkDefault (timezoneEnabled && globalConfig.platform.timeZone == null);
    };

    # Logging - from globalConfig
    logging = {
      inherit (globalConfig.logging) enable listener;
      journalClient = {
        inherit (globalConfig.logging) enable;
      };
    };

    security = {
      fail2ban.enable = globalConfig.security.ssh.debug.enable or false;

      # Debug SSH (unprotected)
      ssh.debug.enable = lib.mkDefault (globalConfig.security.ssh.debug.enable or false);

      # Release SSH: posture owns the enable; keys/principals/options come from
      # the ghaf.org translation layer, not from this base.
      ssh.release.enable = lib.mkDefault (globalConfig.security.ssh.release.enable or false);
      spire.agents.downstream = {
        enable = globalConfig.spire.enable or false;
        logLevel = if globalConfig.spire.debug then "DEBUG" else "INFO";
      };
    };

    # Networking hosts - from hostConfig (for vm-networking.nix to look up MAC/IP)
    networking.hosts = hostConfig.networking.hosts or { };
    # Common namespace - from hostConfig (previously from commonModule in modules.nix)
    common = hostConfig.common or { };

    # User configuration - from hostConfig
    users = {
      profile = hostConfig.users.profile or { };
      admin = hostConfig.users.admin or { };
      managed = hostConfig.users.managed or [ ];
    };

    # GIVC configuration - from globalConfig
    givc = {
      enable = globalConfig.givc.enable or false;
      debug = globalConfig.givc.debug or false;
    };

    # Security - from globalConfig
    security.audit.enable = lib.mkDefault (globalConfig.security.audit.enable or false);
  };

  time.timeZone = lib.mkIf (!timezoneEnabled) (lib.mkDefault globalConfig.platform.timeZone);

  environment = {
    systemPackages = [
      pkgs.pulseaudio
      pkgs.pamixer
      pkgs.pipewire
    ]
    ++ lib.optional (config.ghaf.development.debug.tools.enable or false) pkgs.alsa-utils;
  };

  system.stateVersion = lib.trivial.release;

  nixpkgs = {
    buildPlatform.system = globalConfig.platform.buildSystem or "x86_64-linux";
    hostPlatform.system = globalConfig.platform.hostSystem or "x86_64-linux";
  };

  # Udev rules for LED proxy: enable ALSA 'Master Playback Switch' event
  services.udev.extraRules = lib.mkIf ledProxyEnabled ''
    ACTION=="add", SUBSYSTEM=="leds", KERNEL=="*::mute", RUN+="${lib.getExe' pkgs.led-proxy "setup-audio-led"} mute %k"
    ACTION=="add", SUBSYSTEM=="leds", KERNEL=="*::micmute", RUN+="${lib.getExe' pkgs.led-proxy "setup-audio-led"} micmute %k"
  '';
  # Workaround over ALSA bug LED's: reapply LED state after resume
  ghaf.services.power-manager.suspend.extraResumeCommands = lib.mkIf ledProxyEnabled ''
    for led in /sys/class/leds/*::mute; do
      [ -e "$led" ] || continue
      ${lib.getExe' pkgs.led-proxy "setup-audio-led"} mute "$(basename "$led")"
    done
  '';

  microvm = {
    # Optimize is disabled because when it is enabled, qemu is built without libusb
    optimize.enable = false;
    # Sensible defaults - can be overridden via vmConfig
    vcpu = lib.mkDefault 2;
    mem = lib.mkDefault (if isCrosvm then 1024 else 512);
    shares = [
      {
        tag = "ghaf-common";
        source = "/persist/common";
        mountPoint = "/etc/common";
        proto = "virtiofs";
      }
    ];
    vsock.cid = hostConfig.networking.thisVm.cid or 6;

    qemu = lib.mkIf (!isCrosvm) {
      machine =
        {
          # Use the same machine type as the host
          x86_64-linux = "q35";
          aarch64-linux = "virt";
        }
        .${globalConfig.platform.hostSystem or "x86_64-linux"};
      extraArgs = [
        "-device"
        "qemu-xhci"
      ];
    };
    crosvm.extraArgs = lib.optionals isCrosvm [
      "--battery"
      "type=goldfish"
    ];
  };
}
