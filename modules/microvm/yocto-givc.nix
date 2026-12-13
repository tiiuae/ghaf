# SPDX-FileCopyrightText: 2022-2026 TII (SSRC) and the Ghaf contributors
# SPDX-License-Identifier: Apache-2.0
{
  inputs,
  lib,
  pkgs,
  agentAddress,
  adminAddress,
  services,
  graphics,
}:
let
  inherit
    (import "${inputs.givc}/nixos/modules/definitions.nix" {
      inherit lib pkgs;
      config = { };
    })
    agentRulesToCedar
    validateCedarRules
    ;
  policy = validateCedarRules (
    pkgs.writeText "yocto-agent.cedar" (agentRulesToCedar [
      {
        permittedVms = [ adminAddress.name ];
        permittedModules = [
          "systemd"
          "stats"
        ];
      }
    ])
  );
  # Match the GIVC sysvm wire identity. The private key is supplied at boot.
  agent = pkgs.writeText "yocto-agent.json" (
    builtins.toJSON {
      identity = {
        inherit (agentAddress) name;
        type = 8;
        subType = 9;
        parent = "microvm@${agentAddress.name}.service";
      };
      network = {
        admin.transport = adminAddress;
        agent.transport = agentAddress;
        tls = {
          enable = true;
          caCertPath = "/run/givc/ca-cert.pem";
          certPath = "/run/givc/cert.pem";
          keyPath = "/run/givc/key.pem";
        };
      };
      capabilities = {
        inherit services;
      }
      // lib.optionalAttrs (graphics != null) {
        applications = graphics.manifest;
      };
      accessControl = {
        enable = true;
        rulesFile = "/run/givc-agent/rules.cedar";
      };
    }
  );
in
pkgs.runCommand "yocto-givc-config.ext4" { nativeBuildInputs = [ pkgs.e2fsprogs ]; } ''
  mkdir config
  cp ${agent} config/config.json
  cp ${policy} config/rules.cedar
  ${lib.optionalString (graphics != null) graphics.install}
  mkfs.ext4 -q -F -d config -L yocto-config "$out" ${if graphics != null then "12M" else "2M"}
''
