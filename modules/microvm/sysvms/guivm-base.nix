# SPDX-FileCopyrightText: 2022-2026 TII (SSRC) and the Ghaf contributors
# SPDX-License-Identifier: Apache-2.0
#
# GUI VM Base Module (Canonical Reference)
#
# This is the canonical reference for VM base module patterns.
# All other *-base.nix modules should follow this structure.
#
# VM Base Module Pattern:
# =======================
# 1. Function parameters: lib, pkgs, inputs, globalConfig, hostConfig
#    - config is optional (only if VM needs self-reference)
# 2. Set _file for debugging: _file = ./<name>.nix;
# 3. Standard imports: preservation, givc, kernel, vm-modules, profiles
# 4. Use lib.mkDefault for all overrideable options
# 5. Include: system.stateVersion, time.timeZone, nixpkgs.{build,host}Platform
# 6. VM-specific configuration in microvm = { ... }
#
# Composition via specialArgs:
#   - globalConfig: Host's global configuration (debug, development, storage, etc.)
#   - hostConfig: VM-specific config (networking.thisVm, applications, etc.)
#
# Usage in profiles:
#   lib.nixosSystem {
#     modules = [ inputs.self.nixosModules.guivm-base ];
#     specialArgs = lib.ghaf.vm.mkSpecialArgs { ... };
#   }
#
# Then extend with:
#   base.extendModules { modules = [ ../services ]; }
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
  vmName = "gui-vm";
  fprintEnabled = lib.ghaf.features.isEnabledFor globalConfig "fprint" vmName;
  yubikeyEnabled = lib.ghaf.features.isEnabledFor globalConfig "yubikey" vmName;
  brightnessEnabled = lib.ghaf.features.isEnabledFor globalConfig "brightness" vmName;
  fortivpnEnabled = globalConfig.fortivpn.enable or false;
  powerManagerEnabled = lib.ghaf.features.isEnabledFor globalConfig "power-manager" vmName;
  performanceEnabled = lib.ghaf.features.isEnabledFor globalConfig "performance" vmName;
  localeEnabled = lib.ghaf.features.isEnabledFor globalConfig "locale" vmName;
  timezoneEnabled = lib.ghaf.features.isEnabledFor globalConfig "timezone" vmName;
  ledProxyEnabled = lib.ghaf.features.isEnabledFor globalConfig "ledProxy" vmName;
  isCrosvm = config.microvm.hypervisor == "crosvm";

  # The bug-report repo is an org-supplied value. With no value configured
  # there is no repo to file against, so the capability stays off.
  bugReportConfigured =
    config.ghaf.services.github.owner != "" && config.ghaf.services.github.repo != "";
  fleetUrlConfigured = config.ghaf.services.orbit.fleetUrl != "";
  deviceManagerPackage =
    if hostConfig.passthrough.deviceManagerBackend == "ghaf-device-manager" then
      pkgs.ghaf-device-manager
    else
      pkgs.vhotplug;

  # A list of applications from all AppVMs (accessed via hostConfig)
  enabledVms = lib.filterAttrs (_: vm: vm.enable) (hostConfig.appvms or { });
  virtualApps = lib.lists.concatMap (
    vm: map (app: app // { vm = "${vm.name}-vm"; }) vm.applications
  ) (lib.attrsets.mapAttrsToList (name: vm: { inherit name; } // vm) enabledVms);

  # Launchers for all virtualized applications that run in AppVMs
  virtualLaunchers = map (
    app:
    app
    // {
      exec = "${pkgs.givc-cli}/bin/givc-cli ${hostConfig.givc.cliArgs} start app --vm ${app.vm} ${
        lib.strings.toLower (lib.replaceStrings [ " " ] [ "-" ] app.desktopName)
      }";
    }
  ) virtualApps;
  monitorScript = pkgs.writeShellScript "gui-vm-shutdown-debug" ''
    trap 'exit 0' TERM INT
    while true; do
      #echo "========== $(date -Ins) =========="
      #${pkgs.systemd}/bin/systemctl list-jobs --all --no-pager
      #${pkgs.systemd}/bin/systemctl list-units --all --state=deactivating --no-pager
      sleep 10
    done
  '';
  monitorScript_stop = pkgs.writeShellScript "gui-vm-shutdown-debug-stop" ''
    systemd-analyze log-level debug
    trap 'exit 0' TERM INT
    while true; do
      echo "========== $(date -Ins) =========="
      ${pkgs.systemd}/bin/systemctl list-jobs --all --no-pager
      ${pkgs.systemd}/bin/systemctl list-units --all --state=deactivating --no-pager
      echo "--- SESSION 11 CGROUP ---"
      systemd-cgls /user.slice/user-1000.slice/session-11.scope
      systemctl show session-11.scope \
        -p ControlGroup \
        -p MainPID \
        -p TimeoutStopUSec \
        -p Result
      sleep 1
    done
  '';
in
{
  _file = ./guivm-base.nix;

  imports = [
    inputs.self.nixosModules.profiles
    inputs.self.nixosModules.givc
    inputs.self.nixosModules.hardware-x86_64-guest-kernel
    inputs.preservation.nixosModules.preservation
    inputs.self.nixosModules.vm-modules
    inputs.self.nixosModules.theming
  ];

  # Reference services are added by profiles via extendModules
  # See: modules/reference/profiles/mvp-user-trial.nix

  ghaf = {
    theming = {
      enable = lib.mkDefault (globalConfig.theming.enable or false);
      plymouth = {
        enable = lib.mkDefault true;
        bootLabel = lib.mkDefault "Starting desktop...";
      };
      iconTheme = {
        package = lib.mkDefault pkgs.cosmic-icons;
        light = lib.mkDefault "Cosmic";
        dark = lib.mkDefault "Cosmic";
      };
    };
    locales.enable = lib.mkDefault true;

    # Profiles - from globalConfig
    profiles = {
      debug.enable = lib.mkDefault (globalConfig.debug.enable or false);
      release.enable = lib.mkDefault (globalConfig.release.enable or false);
      graphics.enable = true;
    };

    # User accounts - from hostConfig
    # Full user configuration including profile, admin, and managed users
    users = {
      profile = hostConfig.users.profile or { };
      admin = hostConfig.users.admin or { };
      managed = hostConfig.users.managed or [ ];
      adUsers = {
        enable = hostConfig.users.profile.ad-users.enable or false;
        override = hostConfig.users.adUsers.override or { };
      };
      homedUser = {
        enable = hostConfig.users.profile.homed-user.enable or false;
        fidoAuth = true;
      };
    };

    nix.enable = lib.mkDefault (globalConfig.nix.enable or false);
    development = {
      debug.tools.enable = lib.mkDefault (globalConfig.development.debug.tools.enable or false);
      debug.tools.gui.enable = lib.mkDefault (globalConfig.development.debug.tools.enable or false);
    };

    # Networking hosts - from hostConfig
    # Required for vm-networking.nix to look up this VM's MAC/IP
    networking.hosts = hostConfig.networking.hosts or { };
    # Common namespace - from hostConfig
    # Required for killswitch, etc. to access hardware device info
    common = hostConfig.common or { };
    # Enable dynamic hostname export and setter for VMs
    identity = {
      vmHostNameExport.enable = true;
      vmHostNameSetter = lib.mkIf (hostConfig.users.profile.ad-users.enable or false) {
        enable = true;
        prefix = "dev";
      };
    };

    # System
    type = "system-vm";

    systemd = {
      enable = true;
      withName = "guivm-systemd";
      withHomed = true;
      withLocaled = true;
      withNss = true;
      withPolkit = true;
      withResolved = true;
      withTimesyncd = true;
      withDebug = true;
      withHardenedConfigs = true;
    };

    # GIVC configuration - from globalConfig
    givc = {
      enable = globalConfig.givc.enable or false;
      debug = globalConfig.givc.debug or false;
    };
    givc.guivm.enable = true;
    givc.sni.enable = true;

    # Storage - from globalConfig
    storagevm = {
      enable = true;
      name = vmName;
      shared-directories = {
        enable = true;
        isGuiVm = true;
      };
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
        rootNVIndex = "0x81703000"; # TPM2 NV index for gui-vm LUKS key
      };

      tpm.emulated = {
        # Use emulated TPM for non-x86_64 systems when encryption is enabled
        enable =
          (globalConfig.storage.encryption.enable or false)
          && ((globalConfig.platform.hostSystem or "") != "x86_64-linux");
        name = vmName;
      };
    };

    # Create launchers for regular apps running in the GUIVM and virtualized ones if GIVC is enabled
    graphics = {
      boot.enable = lib.mkDefault (globalConfig.graphics.boot.enable or false);

      launchers =
        hostConfig.guivm.applications ++ lib.optionals (globalConfig.givc.enable or false) virtualLaunchers;

      launcherVmIcons = lib.mapAttrs' (
        _: vm:
        lib.nameValuePair vm.name {
          color = vm.borderColor;
          icon = vm.icon or null;
        }
      ) enabledVms;

      cosmic = {
        securityContext.rules = map (vm: {
          identifier = vm.name;
          color = vm.borderColor;
        }) (lib.attrsets.mapAttrsToList (name: vm: { inherit name; } // vm) enabledVms);
      };
    };

    # Logging - from globalConfig
    logging = {
      inherit (globalConfig.logging) enable listener;
      journalClient = {
        inherit (globalConfig.logging) enable;
      };
    };

    # Services
    services = {
      # Firmware - always enabled for GUI VM (hardware passthrough needs it)
      firmware.enable = true;

      # Feature services - controlled via globalConfig.features
      # Configure via ghaf.global-config.features.{fprint,yubikey,brightness}
      # Each feature has: enable (global toggle) and targetVms (list of VMs)
      # Use lib.ghaf.features.isEnabledFor to check if feature is enabled for this VM
      fprint.enable = lib.mkDefault fprintEnabled;
      yubikey.enable = lib.mkDefault yubikeyEnabled;
      brightness.enable = lib.mkDefault brightnessEnabled;
      fortivpn.enable = lib.mkDefault (fortivpnEnabled && (globalConfig.givc.enable or false));
      led-proxy = {
        enable = lib.mkDefault ledProxyEnabled;
        client = {
          enable = lib.mkDefault true;
          leds = [
            "kbd_backlight"
          ];
          enabledbusAccessConfig = lib.mkDefault true;
        };
      };

      user-provisioning.enable = true;

      audio = {
        enable = true;
        role = "client";
        client = {
          pipewireControl.enable = true;
        };
      };

      power-manager = {
        enable = lib.mkDefault powerManagerEnabled;
        vm.enable = true;
        gui.enable = true;
      };

      kill-switch.enable = true;

      performance = {
        enable = lib.mkDefault performanceEnabled;
        gui.enable = true;
      };

      # The owner/repo values come from the ghaf.org translation layer, not
      # from this base.
      github.enable = bugReportConfigured;

      timezone = {
        enable = lib.mkDefault (timezoneEnabled && globalConfig.platform.timeZone == null);
        propagate = true;
      };

      locale = {
        enable = lib.mkDefault localeEnabled;
        propagate = true;
        overrideSystemLocale = true;
      };

      disks.enable = true;

      orbit = {
        # Orbit is platform-enabled, but needs an org-supplied Fleet server to
        # enroll to (the URL itself comes from the ghaf.org translation layer).
        enable = globalConfig.orbit.enable && fleetUrlConfigured;
        inherit (globalConfig.orbit) debug;
        gui.enable = true;
        desktopApp.enable = false;
        # CI/dev injects enroll secret via virtiofs to avoid baking secrets into images.
        enrollSecretPath = "/etc/common/ghaf/fleet/enroll";
        hostnameFile = "/etc/common/ghaf/hostname";
        rootDir = "/etc/common/ghaf/orbit";
        enableScripts = true;
        hostIdentifier = "specified";
        osqueryPackage = lib.mkForce pkgs."osquery-with-hostname";
      };
    };

    xdgitems.enable = true;

    security = {
      # Audit - from globalConfig
      audit.enable = lib.mkDefault (globalConfig.security.audit.enable or false);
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
  };

  time.timeZone = lib.mkIf (!timezoneEnabled) (lib.mkDefault globalConfig.platform.timeZone);
  boot.kernelParams = [
    "console=ttyS0,115200"
    "systemd.log_target=console"
    "systemd.log_level=debug"
    "systemd.show_status=yes"
    # Kernel-level maximum verbosity
    "loglevel=8" # kernel printk: 8 = debug (0-7 normal, 8 = all KERN_DEBUG)
    "ignore_loglevel" # print all kernel messages regardless of loglevel
    "earlyprintk=serial,ttyS0,115200" # very early boot messages (before console init)
    "debug" # enables extra kernel debug output
    "systemd.log_color=0" # cleaner serial output
  ];

  systemd.services.gui-vm-shutdown-debug = {
    description = "Monitor GUI-VM systemd shutdown jobs";
    enable = true;

    unitConfig = {
      DefaultDependencies = false;
      Before = [ "shutdown.target" ];
      Conflicts = [ "shutdown.target" ];
    };
    wantedBy = [ "multi-user.target" ];

    serviceConfig = {
      Type = "simple";
      ExecStart = monitorScript;
      Restart = "always";
      KillMode = "process";
      # TimeoutStopSec = "5s";
      StandardOutput = "journal+console";
      StandardError = "journal+console";

      RemainAfterExit = true;
      ExecStop = monitorScript_stop;
      TimeoutStopSec = "30s";

      # Override whatever module injected User=testuser / Group=tty
      User = lib.mkForce "root";
      Group = lib.mkForce "root";
    };
  };

  services.journald.settings.Journal = {
    Storage = "persistent";
    # SystemMaxUse = "1G";
    ForwardToConsole = true;
    TTYPath = "/dev/ttyS0";
    MaxLevelConsole = "debug";
  };
  environment = {
    systemPackages = [
      pkgs.ctrl-panel
      pkgs.waypipe
      pkgs.wlopm
    ]
    # For GIVC debugging/testing
    ++ lib.optional (globalConfig.debug.enable or false) pkgs.givc-cli
    # Packages for checking hardware acceleration
    ++ lib.optionals (globalConfig.debug.enable or false) [
      pkgs.mesa-demos
      pkgs.libva-utils
      pkgs.glib
    ]
    ++ [ deviceManagerPackage ]
    ++ [ pkgs.xrdb ];
    sessionVariables = lib.optionalAttrs (globalConfig.debug.enable or false) (
      {
        GIVC_NAME = "admin-vm";
        GIVC_ADDR = hostConfig.networking.hosts."admin-vm".ipv4 or "192.168.100.5";
        GIVC_PORT = "9001";
      }
      // lib.optionalAttrs (hostConfig.givc.enableTls or false) {
        GIVC_CA_CERT = "/run/givc/ca-cert.pem";
        GIVC_HOST_CERT = "/run/givc/cert.pem";
        GIVC_HOST_KEY = "/run/givc/key.pem";
      }
    );
    # Add flatpak desktop entries if the flatpak VM is enabled AND its share is
    # actually provisioned. Enabling the VM and granting it the share are two separate decisions.
    profiles = lib.optionals (
      (hostConfig.appvms.flatpak.enable or false)
      && (hostConfig.sharedVmDirectory.enable or false)
      && builtins.elem "flatpak-vm" (hostConfig.sharedVmDirectory.vms or [ ])
    ) [ "/Shares/Unsafe flatpak-vm share/.flatpak-share" ];
  };

  system.stateVersion = lib.trivial.release;

  nixpkgs = {
    buildPlatform.system = globalConfig.platform.buildSystem or "x86_64-linux";
    hostPlatform.system = globalConfig.platform.hostSystem or "x86_64-linux";
  };

  microvm = {
    optimize.enable = false;
    # Sensible defaults - can be overridden via vmConfig
    vcpu = lib.mkDefault 6;
    mem = lib.mkDefault 6144;
    vsock.cid = hostConfig.networking.thisVm.cid or 5;
    shares = [
      {
        tag = "ghaf-common";
        source = "/persist/common";
        mountPoint = "/etc/common";
        proto = "virtiofs";
      }
    ];

    qemu = lib.mkIf (!isCrosvm) {
      extraArgs = [
        "-device"
        "qemu-xhci"
      ];

      machine =
        {
          # Use the same machine type as the host
          x86_64-linux = "q35";
          aarch64-linux = "virt";
        }
        .${globalConfig.platform.hostSystem or "x86_64-linux"};
    };
    crosvm.extraArgs = lib.optionals isCrosvm [
      "--battery"
      "type=goldfish"
    ];
  };
}
