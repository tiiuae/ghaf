# SPDX-FileCopyrightText: 2022-2026 TII (SSRC) and the Ghaf contributors
# SPDX-License-Identifier: Apache-2.0
{
  config,
  lib,
  ...
}:
let
  cfg = config.ghaf.givc;
  inherit (lib)
    mkOption
    mkEnableOption
    mkIf
    types
    optionalString
    ;

  addressSubmodule = types.submodule {
    options = {
      name = mkOption {
        description = "Name of the IP range for parsing";
        type = types.str;
      };
      addr = mkOption {
        description = "IP address of admin server";
        type = types.str;
      };
      port = mkOption {
        description = "Port of admin server";
        type = types.str;
      };
      protocol = mkOption {
        description = "Protocol of admin server";
        type = types.enum [
          "tcp"
          "unix"
          "vsock"
        ];
      };
    };
  };

  # Safe access for VMs which don't have ghaf.virtualization.microvm options
  mitmEnabled =
    (config.ghaf.virtualization.microvm.idsvm.enable or false)
    && (config.ghaf.virtualization.microvm.idsvm.mitmproxy.enable or false);
  idsExtraArgs = optionalString mitmEnabled "--user-data-dir=/home/${config.ghaf.users.appUser.name}/.config/google-chrome/Default --test-type --ignore-certificate-errors-spki-list=Bq49YmAq1CG6FuBzp8nsyRXumW7Dmkp7QQ/F82azxGU=";
in
{
  _file = ./common.nix;

  options.ghaf.givc = {
    enable = mkEnableOption "gRPC inter-vm communication (GIVC)";
    debug = mkEnableOption "GIVC debug mode";
    accessControl = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = config.ghaf.givc.enableTls;
        description = "Whether to enable access control for GIVC. Defaults to true if enableTls is true.";
      };
      adminRules = mkOption {
        description = ''
          Defines access control policies for the GIVC Admin server.
          Direct agent-to-agent communication is generally discouraged,
          so the Admin server primarily functions as a proxy routing requests
          between agents. This option defines admin rules, which a non admin VM can push to the admin.
          The config in example allows `gui-vm` to start an application on `chrome-vm`
        '';
        example = [
          {
            from = [
              "gui-vm"
            ];
            to = [ "chrome-vm" ];
            permittedRequests = [ "StartApplication" ];
          }
        ];
        type = types.listOf types.adminRulesType;
        default = [ ];
      };
    };
    enableTls = mkOption {
      description = "Enable TLS for gRPC communication globally, or disable for debugging.";
      type = types.bool;
      default = true;
    };
    idsExtraArgs = mkOption {
      description = "Extra arguments for applications when IDS/MITM is enabled.";
      type = types.str;
    };
    appPrefix = mkOption {
      description = "Common application path prefix.";
      type = types.str;
    };
    adminConfig = mkOption {
      description = "Admin server configuration.";
      type = types.submodule {
        options = {
          name = mkOption {
            description = "Host name of admin server";
            type = types.str;
          };
          addresses = mkOption {
            description = "Addresses of admin server";
            type = types.listOf addressSubmodule;
          };
        };
      };
    };
    cliArgs = mkOption {
      description = "Arguments for the givc-cli to contact the admin service.";
      type = types.str;
      default = "";
    };
  };

  config = mkIf cfg.enable {
    # A socket or event bridge port admits only the VM at its other end; a
    # listening event bridge names it as its permitted source. The agent port
    # admits only Ghaf VMs.
    ghaf.firewall.allowedTCPPorts =
      let
        vms = lib.filter (name: config.ghaf.networking.hosts ? ${name}) config.ghaf.common.vms;
        agents = lib.filter (service: service.enable) [
          config.givc.sysvm
          config.givc.appvm
          config.givc.host
        ];
        bridgePeer =
          bridge:
          if bridge.transport.name == config.networking.hostName then
            bridge.consumer.permittedSource
          else
            bridge.transport.name;
        bridges =
          lib.concatMap
            (
              service:
              lib.optionals (
                service.enable && service.capabilities.socketProxy.enable
              ) service.capabilities.socketProxy.sockets
              ++ lib.optionals (
                service.enable && (service.capabilities.eventProxy.enable or false)
              ) service.capabilities.eventProxy.events
            )
            [
              config.givc.sysvm
              config.givc.appvm
            ];
      in
      map (bridge: {
        port = lib.toInt (toString bridge.transport.port);
        from = [ (bridgePeer bridge) ];
      }) bridges
      ++ lib.optionals (vms != [ ]) (
        map (service: {
          port = lib.toInt service.network.agent.transport.port;
          from = vms;
        }) agents
      );

    assertions = [
      {
        assertion = cfg.debug -> (!config.ghaf.logging.enable);
        message = "Do not enable givc debug and logging simultaneously, you may leak private information.";
      }
      {
        # Guard against the fail-open-by-omission class: when access control is
        # on, every GIVC service enabled on this VM must also enable its own
        # accessControl, or its Cedar interceptor is never installed (allow-all).
        assertion =
          cfg.accessControl.enable
          -> lib.all (svc: svc.enable -> svc.accessControl.enable) [
            config.givc.sysvm
            config.givc.appvm
            config.givc.host
            config.givc.admin
          ];
        message = "ghaf.givc.accessControl.enable is set but an enabled GIVC service on this VM left its own accessControl disabled (fail-open). Set givc.<type>.accessControl.enable = config.ghaf.givc.accessControl.enable.";
      }
    ];

    # Build admin address here (inside config block) to defer hosts evaluation
    # Use 'or' pattern to handle case where admin-vm isn't yet in hosts during evaluation
    ghaf.givc =
      let
        inherit (config.ghaf.networking) hosts;
        adminAddr = hosts."admin-vm".ipv4 or "192.168.100.5"; # fallback to default admin-vm IP
        adminAddress = {
          name = "admin-vm";
          addr = adminAddr;
          port = "9001";
          protocol = "tcp";
        };
      in
      {
        inherit idsExtraArgs;
        appPrefix = "/run/current-system/sw/bin";
        cliArgs = builtins.replaceStrings [ "\n" ] [ " " ] ''
          --name ${adminAddress.name}
          --addr ${adminAddress.addr}
          --port ${adminAddress.port}
          ${optionalString config.ghaf.givc.enableTls "--cacert /run/givc/ca-cert.pem"}
          ${optionalString config.ghaf.givc.enableTls "--cert /run/givc/cert.pem"}
          ${optionalString config.ghaf.givc.enableTls "--key /run/givc/key.pem"}
          ${optionalString (!config.ghaf.givc.enableTls) "--notls"}
        '';
        # Givc admin server configuration
        adminConfig = {
          inherit (adminAddress) name;
          addresses = [
            adminAddress
          ];
        };
      };

    givc = {
      sysvm = mkIf config.givc.sysvm.enable {
        accessControl = {
          enable = cfg.accessControl.enable;
          agentRules = [
            {
              permittedVms = [ cfg.adminConfig.name ];
              permittedModules = [ "stats" ];
            }
          ];
        };
      };
      appvm = mkIf config.givc.appvm.enable {
        accessControl = {
          enable = cfg.accessControl.enable;
          agentRules = [
            {
              permittedVms = [ cfg.adminConfig.name ];
              permittedModules = [ "stats" ];
            }
          ];
        };
      };
      host = mkIf config.givc.host.enable {
        accessControl = {
          enable = cfg.accessControl.enable;
          agentRules = [
            {
              permittedVms = [ cfg.adminConfig.name ];
              permittedModules = [ "stats" ];
            }
          ];
        };
      };
      admin = mkIf config.givc.admin.enable {
        accessControl = {
          enable = cfg.accessControl.enable;
        };
      };
    };

    systemd.services = mkIf (config.givc.sysvm.enable || config.givc.host.enable) {
      "givc-${config.networking.hostName}".environment.GIVC_INTERNAL_INTERFACE =
        if config.givc.host.enable then
          config.ghaf.host.networking.bridgeNicName
        else
          config.ghaf.networking.hosts.${config.networking.hostName}.interfaceName;
    };
    systemd.user.services = mkIf config.givc.appvm.enable {
      "givc-${config.networking.hostName}".environment.GIVC_INTERNAL_INTERFACE =
        config.ghaf.networking.hosts.${config.networking.hostName}.interfaceName;
    };
  };
}
