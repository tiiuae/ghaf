# SPDX-FileCopyrightText: 2022-2026 TII (SSRC) and the Ghaf contributors
# SPDX-License-Identifier: Apache-2.0
{ lib, ... }:
{
  _file = ./default.nix;

  imports = [ ./suricata.nix ];

  options.ghaf.virtualization.microvm.idsvm.trafficAnalysis = {
    enable = lib.mkEnableOption "network traffic analysis of the mirrored traffic on ids-vm";
    tool = lib.mkOption {
      type = lib.types.enum [ "suricata" ];
      default = "suricata";
      description = "Tool that analyses the mirrored traffic on ids-vm.";
    };
  };
}
