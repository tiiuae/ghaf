# SPDX-FileCopyrightText: 2022-2026 TII (SSRC) and the Ghaf contributors
# SPDX-License-Identifier: Apache-2.0
{
  config,
  lib,
  options,
  ...
}:
let
  cfg = config.ghaf.givc.host;
  policycfg = config.ghaf.givc.policyClient;
  inherit (lib)
    mapAttrs
    mkEnableOption
    mkIf
    optionalString
    optionals
    ;
  tlsStoragePath = "/persist/storagevm/givc";
in
{
  _file = ./host.nix;

  options.ghaf.givc.host = {
    enable = mkEnableOption "the host GIVC module.";
  };

  options.givc.host.capabilities.applications = lib.mkOption {
    inherit (options.givc.appvm.capabilities.applications) type;
    default = [ ];
    description = "Applications the host exposes through GIVC.";
  };

  config = mkIf (cfg.enable && config.ghaf.givc.enable) {
    assertions = [
      {
        assertion = !config.ghaf.givc.policyAdmin.enable;
        message = "Policy admin cannot be enabled in host.";
      }
    ];
    #Access control rules for host.
    ghaf.givc.accessControl.adminRules = [
      {
        from = [ config.networking.hostName ];
        permittedRequests = [
          "GetUnitStatus"
          "RegisterService"
          "StartService"
          "StopService"
          "Suspend"
          "Wakeup"
        ];
      }
    ];
    givc.host = {
      enable = true;
      inherit (config.ghaf.givc) debug;

      # Closure updates (`ota-update cachix`) shell out to `nix build`, so they
      # put the Nix binary in the agent's PATH. The verity scheme replaces whole
      # root images A/B instead and its store is read-only, so that mode cannot
      # be used there. shipping Nix on it would only add a package manager
      # with store-write capability to an appliance that cannot run it.
      closureUpdates =
        !((options ? ghaf.partitioning.verity.enable) && config.ghaf.partitioning.verity.enable);

      network = {
        agent.transport = {
          name = config.networking.hostName;
          addr = config.ghaf.networking.hosts.${config.networking.hostName}.ipv4;
          port = "9000";
        };
        tls.enable = config.ghaf.givc.enableTls;
        admin.transport = lib.head config.ghaf.givc.adminConfig.addresses;
      };
      capabilities = {
        services = [
          "reboot.target"
          "poweroff.target"
          "suspend.target"
        ]
        ++ optionals config.ghaf.services.performance.host.tuned.enable (
          map (profile: "${profile}.service") config.ghaf.services.performance.host.tuned.profileNames
        )
        ++ optionals config.ghaf.services.orbit.host.enable [
          "${config.ghaf.services.orbit.host.wipeService}.service"
        ];
        vmServices = {
          adminVm = optionalString (
            config.ghaf.common.adminHost != null
          ) "microvm@${config.ghaf.common.adminHost}.service";
          systemVms = map (vmName: "microvm@${vmName}.service") config.ghaf.common.systemHosts;
          appVms = map (vmName: "microvm@${vmName}.service") (
            builtins.filter (
              vmName: config.systemd.services."microvm@${vmName}".enable or true
            ) config.ghaf.common.appHosts
          );
        };
        update.enable = true;
        policy = mkIf policycfg.enable {
          enable = true;
          inherit (policycfg) storePath;
          policies = mapAttrs (_name: value: value.dest) policycfg.policies;
        };
      };
    };

    givc.tls = {
      enable = config.ghaf.givc.enableTls;
      agents = lib.attrsets.mapAttrsToList (n: v: {
        name = n;
        addr = v.ipv4;
      }) config.ghaf.networking.hosts;
      generatorHostName = config.networking.hostName;
      storagePath = tlsStoragePath;
    };

    ghaf.security.audit.extraRules = [
      "-w /etc/givc/ -p wa -k givc-${config.networking.hostName}"
    ];
  };
}
