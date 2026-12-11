# SPDX-FileCopyrightText: 2022-2026 TII (SSRC) and the Ghaf contributors
# SPDX-License-Identifier: Apache-2.0
{
  config,
  lib,
  ...
}:
let
  cfg = config.ghaf.reference.profiles.mvp-user-trial;
  allowedVms = [
    "business-vm"
    "chrome-vm"
    "comms-vm"
    "flatpak-vm"
  ];
in
{
  _file = ./mvp-user-trial.nix;

  options.ghaf.reference.profiles.mvp-user-trial = {
    enable = lib.mkEnableOption "the mvp configuration for apps and services";
  };

  config = lib.mkIf cfg.enable {
    ghaf = {

      # Setup user profiles
      users.profile = {
        homed-user.enable = true;
        ad-users.enable = false;
        mutable-users.enable = false;
      };

      virtualization = {
        # Enable shared directories for the selected VMs
        microvm-host.sharedVmDirectory.vms = [
          "business-vm"
          "comms-vm"
          "chrome-vm"
          "flatpak-vm"
        ];

        microvm = {
          appvm = {
            enable = true;
            vms = {
              business.enable = true;
              chrome.enable = true;
              comms.enable = true;
              flatpak.enable = true;
              gala.enable = false;
              media.enable = !config.ghaf.reference.appvms.ephemeralMedia.enable;
            };
          };
        };

        # System-VM policy.
        #
        # The COMPOSITION of the system VMs -- turning each *Base option into an
        # evaluatedConfig and threading applyVmConfig -- now lives in
        # modules/profiles/laptop-x86.nix, which binds all four under
        # lib.mkDefault. This profile supplies only what makes it the Ghaf
        # reference product, and it does so through
        # ghaf.virtualization.vmConfig.sysvms.<vm>.extraModules: the same
        # declared option a downstream project uses.
        #
        # It also means this file no longer calls lib.ghaf.vm.applyVmConfig,
        # mkSpecialArgs or mkHostConfig -- it has no dependency on ghaf
        # internals.
        vmConfig.sysvms = {
          guivm.extraModules = [
            # Reference services and personalization
            ../services
            ../programs
            {
              # Forward host reference services config to guivm
              ghaf.reference.services = {
                inherit (config.ghaf.reference.services)
                  enable
                  wireguard-gui
                  ;
              };
            }
          ];

          netvm.extraModules = [
            ../services
            # Forward host reference services config to netvm
            {
              ghaf.reference = {
                services = {
                  inherit (config.ghaf.reference.services)
                    enable
                    dendrite
                    proxy-business
                    ;
                  google-chromecast = {
                    inherit (config.ghaf.reference.services.google-chromecast) enable vmName;
                  };
                  chromecast = {
                    inherit (config.ghaf.reference.services.chromecast) internalNic;
                  };
                };
              };
            }
          ];
        };
      };

      hardware.passthrough = {
        mode = "dynamic";

        VMs = {
          # Device names are defined in reference hardware modules (e.g., x1-gen11.nix)
          gui-vm.permittedDevices = [
            "crazyradio0" # Bitcraze Crazyradio PA
            "crazyradio1"
            "crazyfile0" # Bitcraze Crazyradio file interface
            "fpr0" # Fingerprint reader
            "usbKBD" # External USB keyboard
            "xbox0" # Xbox controller
            "xbox1"
            "xbox2"
          ];
          comms-vm.permittedDevices = [ "gps0" ]; # GPS dongle
          audio-vm.permittedDevices = [ "bt0" ]; # Bluetooth adapter
          business-vm.permittedDevices = [ "cam0" ]; # Internal webcam
        };
        usb = {
          guivmRules = lib.mkOptionDefault [
            {
              description = "Fingerprint Readers for GUIVM";
              targetVm = "gui-vm";
              allow = config.ghaf.reference.passthrough.usb.fingerprintReaders;
            }
          ];
        };

        vhotplug = {
          prependUsbRules = lib.optionals config.ghaf.profiles.debug.enable [
            {
              description = "USB mass storage";
              allowedVms = [
                "gui-vm"
                "chrome-vm"
              ];
              allow = [
                {
                  interfaceClass = 8;
                  interfaceSubclass = 6;
                  description = "Mass Storage - SCSI (USB drives)";
                }
              ];
            }
          ];

          # postpendUsbRules runs after business.nix's own rule, so its silent auto-attach wins first.
          # Only built-in cameras carry the kill switch tag; USB webcams match the second rule.
          postpendUsbRules = [
            {
              description = "Built-in cameras";
              tag = "cam";
              inherit allowedVms;
              allow = [
                {
                  interfaceClass = 14;
                  removable = [
                    "fixed"
                    "unknown"
                  ];
                  description = "Video (built-in cameras)";
                }
              ]
              ++ config.ghaf.reference.passthrough.usb.internalWebcams;
            }
            {
              description = "Webcams";
              inherit allowedVms;
              allow = [
                {
                  interfaceClass = 14;
                  description = "Video (USB Webcams)";
                }
              ];
            }
          ];
        };
      };

      reference = {
        appvms = {
          enable = true;
          business.enable = true;
          chrome.enable = true;
          ephemeralChrome.enable = lib.mkDefault config.ghaf.profiles.debug.enable;
          ephemeralMedia.enable = lib.mkDefault (
            config.ghaf.profiles.debug.enable && (config.ghaf.profiles.laptop-x86.enable or false)
          );
          comms.enable = true;
          flatpak.enable = true;
          media.enable = true;
        };

        services = {
          enable = true;
          dendrite = false;
          proxy-business = lib.mkForce config.ghaf.virtualization.microvm.appvm.vms.business.enable;
          google-chromecast = {
            enable = true;
            vmName = "chrome-vm";
          };
          wireguard-gui = true;
        };

        desktop.applications.enable = true;
        desktop.ghaf-intro.enable = true;
      };

      profiles.laptop-x86.enable = true;

      # Disk encryption - deferred to first boot
      storage.encryption = {
        enable = true;
        deferred = true;
      };

      # Enable audit
      security.audit.enable = true;

      services = {
        # Enable kill switch
        kill-switch.enable = true;
      };
    };
  };
}
