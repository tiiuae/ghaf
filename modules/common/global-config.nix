# SPDX-FileCopyrightText: 2022-2026 TII (SSRC) and the Ghaf contributors
# SPDX-License-Identifier: Apache-2.0
#
# Global Configuration Options Module
#
# This module defines the ghaf.global-config option type for host-level settings.
# The actual global config values are created by lib.ghaf.mkGlobalConfig and
# passed to VMs via specialArgs (globalConfig).
#
# Usage:
#   # Set options on host (these propagate via lib.ghaf.mkGlobalConfig)
#   ghaf.profiles.debug.enable = true;
#   ghaf.security.ssh.debug.enable = true;
#
#   # VMs receive globalConfig via specialArgs, created by profiles
#   # See: modules/profiles/laptop-x86.nix, lib/global-config.nix
#
{
  config,
  lib,
  ...
}:
{
  _file = ./global-config.nix;

  options.ghaf.global-config = lib.mkOption {
    type = lib.types.globalConfig;
    default = { };
    description = "Global configuration options that propagate to all VMs via specialArgs.";
  };

  config = {
    ghaf.global-config = {
      # Populate platform information from host config
      platform = {
        buildSystem = lib.mkDefault config.nixpkgs.buildPlatform.system;
        hostSystem = lib.mkDefault config.nixpkgs.hostPlatform.system;
        timeZone = lib.mkDefault config.time.timeZone;
      };

      # Carry ghaf.org into global-config for the guests
      org = config.ghaf.org;

      # Propagate host storeOnDisk setting to global-config for VMs. The
      # microvm module isn't imported by non-VM configs (e.g. installers),
      # so fall back to the submodule's own defaults (storeOnDisk disabled).
      storage.storeOnDisk = config.ghaf.virtualization.microvm.storeOnDisk or { };

      # Propagate IDS-VM passive monitoring flags so VMs can check globalConfig.idsvm.passiveMonitor.*
      idsvm.passiveMonitor = {
        enable = lib.mkDefault config.ghaf.virtualization.microvm.idsvm.passiveMonitor.enable;
        external = lib.mkDefault config.ghaf.virtualization.microvm.idsvm.passiveMonitor.external;
        internal = lib.mkDefault config.ghaf.virtualization.microvm.idsvm.passiveMonitor.internal;
        snaplen = lib.mkDefault config.ghaf.virtualization.microvm.idsvm.passiveMonitor.snaplen;
        netem = lib.mkDefault config.ghaf.virtualization.microvm.idsvm.passiveMonitor.netem;
        flowBytes = lib.mkDefault config.ghaf.virtualization.microvm.idsvm.passiveMonitor.flowBytes;
      };
      idsvm.trafficAnalysis = {
        enable = lib.mkDefault config.ghaf.virtualization.microvm.idsvm.trafficAnalysis.enable;
        tool = lib.mkDefault config.ghaf.virtualization.microvm.idsvm.trafficAnalysis.tool;
      };

      logging.listener.address = lib.mkIf (
        config.ghaf.global-config.logging.enable && config.ghaf.common.adminHost != null
      ) (lib.mkDefault config.ghaf.networking.hosts.admin-vm.ipv4);
      logging.listener.serverName = lib.mkIf (
        config.ghaf.global-config.logging.enable && config.ghaf.common.adminHost != null
      ) (lib.mkDefault "admin-vm");
    };
  };
}
