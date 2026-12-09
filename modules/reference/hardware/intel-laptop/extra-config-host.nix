# SPDX-FileCopyrightText: 2022-2026 TII (SSRC) and the Ghaf contributors
# SPDX-License-Identifier: Apache-2.0
{ config, lib, ... }:
{
  # Keep the recovery menu available without delaying every normal boot by the
  # systemd-boot default timeout.
  boot.loader.timeout = lib.mkDefault 1;

  ghaf = {
    virtualization.microvm.runtimeAppvm.enable = lib.mkDefault config.ghaf.profiles.debug.enable;

    hardware.usb.authorization = {
      enable = lib.mkDefault true;
      deauthorizeUnmatched = lib.mkDefault true;
    };

    services.power-manager.suspend = {
      mode = lib.mkDefault "auto";
      s2idleModels = [ "System76 Darter Pro" ];
    };

    # Generic Intel laptop targets exercise the complete Crosvm stack. Keep
    # machine-specific targets on their existing VMM selections.
    #
    # mkDefault, so a downstream product can select a different VMM without
    # mkForce.
    virtualization.vmConfig = {
      defaultSysVmVmm = lib.mkDefault "crosvm";
      defaultAppVmVmm = lib.mkDefault "crosvm";
      # vm-tpm wires TPM passthrough for encrypted Crosvm variants.
      sysvms.adminvm.vmm = lib.mkDefault "crosvm";
    };
  };

  # Add system76 and system76-io kernel modules to host
  hardware.system76.kernel-modules.enable = true;

  # Deauthorizing the X1 Carbon's LJCA camera bridge mid ov2740 probe hangs
  # i2c_del_adapter and with it ghaf-device-manager. The MIPI camera is unused.
  boot.blacklistedKernelModules = [
    "usb_ljca"
    "ov2740"
  ];
}
