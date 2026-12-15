# SPDX-FileCopyrightText: 2022-2026 TII (SSRC) and the Ghaf contributors
# SPDX-License-Identifier: Apache-2.0
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.ghaf.firewall.attack-mitigation;
  bridge = config.ghaf.host.networking.bridgeNicName;

  inherit (lib)
    mkOption
    mkEnableOption
    mkAfter
    mkForce
    mkIf
    types
    ;
  iproute = lib.getExe' pkgs.iproute2;
  ebtables = lib.getExe' config.ghaf.firewall.iptablesPackage "ebtables";

  floodType = types.submodule {
    options = {
      burstNum = mkOption {
        type = types.int;
        description = "Number of packets allowed in a short time before blacklisting";
      };
      maxPacketFreq = mkOption {
        type = types.str;
        description = "Maximum average packet rate allowed from a single IP before blacklisting.";
      };
    };
  };

  vms = config.microvm.vms or { };
  externalTaps = lib.mapAttrs (_: vm: vm.evaluatedConfig.external.networking) (
    lib.filterAttrs (_: vm: vm.evaluatedConfig.external.networking or null != null) vms
  );
  tapHosts = (lib.intersectAttrs vms config.ghaf.networking.hosts) // externalTaps;

  # Per-tap source checks for the VM bridge. A gateway forwards outside
  # sources, so only its use of another guest's address is dropped.
  macIpSpoofingRules = lib.concatStrings (
    lib.mapAttrsToList (
      name: vm:
      let
        host = tapHosts.${name};
        net =
          if externalTaps ? ${name} then
            {
              enable = true;
              isGateway = false;
            }
          else
            (lib.ghaf.vm.getConfig vm).ghaf.virtualization.microvm.vm-networking;
        rule = match: "${ebtables} -t nat -A PREROUTING -i tap-${name} ${match}\n";
      in
      lib.optionalString net.enable (
        rule "! -s ${host.mac} -j DROP"
        + (
          if net.isGateway then
            rule "-p IPv4 --ip-src ${host.ipv4} -j ACCEPT"
            + rule "-p IPv4 --ip-src ${host.ipv4}/${toString host.ipv4SubnetPrefixLength} -j DROP"
          else
            rule "-p IPv4 ! --ip-src ${host.ipv4} -j DROP"
        )
      )
    ) vms
  );
in
{
  _file = ./attack-mitigation.nix;

  options.ghaf.firewall.attack-mitigation = {

    enable = mkEnableOption "Attack mitigation features integrated into the firewall" // {
      default = true;
    };

    # SSH flood mitigation options
    ssh = mkOption {
      type = types.submodule {
        options = {
          enable = mkEnableOption "SSH flood mitigation";
          rule = mkOption {
            type = floodType;
            default = {
              burstNum = 5;
              maxPacketFreq = "30/minute";
            };
            description = "Flood rule parameters for SSH";
          };
        };
      };
      default = {
        enable = false;
        rule = {
          burstNum = 5;
          maxPacketFreq = "30/minute";
        };
      };
      description = "SSH flood mitigation settings";
    };

    # Ping (icmp) flood mitigation options
    ping = mkOption {
      type = types.submodule {
        options = {
          enable = mkEnableOption "Ping flood mitigation" // {
            default = true;
          };
          rule = mkOption {
            type = floodType;
            # Load-bearing: any definition of `ping.rule`, even behind a false
            # mkIf, suppresses the aggregate `ping` default below and would
            # leave burstNum/maxPacketFreq unset. `ssh.rule` does the same.
            default = {
              burstNum = 10;
              maxPacketFreq = "60/min";
            };
            description = "Flood rule parameters for Ping";
          };
        };
      };
      default = {
        enable = true;
        rule = {
          burstNum = 10;
          maxPacketFreq = "60/min";
        };
      };
      description = "Ping flood mitigation settings";
    };

    arpSpoofing.enable = mkEnableOption "dropping ARP on the VM taps, for guests with static ARP entries";

    macIpSpoofing.enable = mkEnableOption "guest MAC/IP source filtering on the VM bridge";
  };

  config = mkIf cfg.enable (
    lib.mkMerge [
      {
        assertions = [
          {
            assertion =
              !(lib.hasAttr "allowPing" config.ghaf.firewall.extraOptions)
              ||
                config.ghaf.firewall.extraOptions.allowPing != config.ghaf.firewall.attack-mitigation.ping.enable;
            message = "ghaf.firewall.extraOptions.allowPing and ghaf.firewall.attack-mitigation.ping.enable cannot be set at the same time";
          }
          {
            assertion = (cfg.arpSpoofing.enable || cfg.macIpSpoofing.enable) -> config.ghaf.type == "host";
            message = "ghaf.firewall.attack-mitigation.arpSpoofing and macIpSpoofing only apply on the host, where the VM taps are";
          }
        ];
        ghaf.firewall = {
          attack-mitigation = {
            # Debug images get a higher ping limit. With the production limit, a fast
            # ping during debugging gets the sending host blacklisted.
            ping.rule = mkIf (config.ghaf.profiles.debug.enable or false) (
              lib.mkDefault {
                burstNum = 100;
                maxPacketFreq = "3600/minute";
              }
            );

            # Debug images get a higher SSH connection limit. Developers open many
            # short SSH sessions, and the production limit would blacklist their host.
            ssh.rule = mkIf (config.ghaf.profiles.debug.enable or false) (
              lib.mkDefault {
                burstNum = 100;
                maxPacketFreq = "1000/minute";
              }
            );
          };

          # ssh syn flood protection
          tcpBlacklistRules = mkIf cfg.ssh.enable [
            {
              port = builtins.head config.services.openssh.ports;
              trackingSize = 100;
              inherit (cfg.ssh.rule) burstNum;
              inherit (cfg.ssh.rule) maxPacketFreq;
            }
          ];
          # ping flood protection
          extraOptions = mkIf cfg.ping.enable {
            allowPing = mkForce false;
            extraCommands = mkAfter ''
               # Accept normal ICMP requests (only if not blacklisted)
              ${config.ghaf.firewall.cmd} -I ${config.ghaf.firewall.chainNamePrefix}in-filter -p icmp --icmp-type echo-request -m mark ! --mark ${config.ghaf.firewall.blacklistFwMarkNum} -j ACCEPT
               # Blacklist when rate exceeded
              ${config.ghaf.firewall.cmd} -I ${config.ghaf.firewall.chainNamePrefix}in-filter -p icmp --icmp-type echo-request \
                -m hashlimit \
                --hashlimit-above ${toString cfg.ping.rule.maxPacketFreq} \
                --hashlimit-burst ${toString cfg.ping.rule.burstNum} \
                --hashlimit-mode srcip \
                --hashlimit-name ICMP_PER_IP \
                -j ${config.ghaf.firewall.chainNamePrefix}blacklist-add
            '';
          };
        };
      }

      (mkIf cfg.arpSpoofing.enable {
        networking.firewall.extraCommands = mkAfter ''
          ${ebtables} -A INPUT -p arp -j DROP -i tap-+
          ${ebtables} -A FORWARD -p arp -j DROP -i tap-+
        '';
      })

      (mkIf cfg.macIpSpoofing.enable {
        assertions = [
          {
            # A drop-in for a unit microvm.nix no longer ships would do nothing.
            assertion = config.systemd.services."microvm-tap-interfaces@".serviceConfig ? ExecStart;
            message = "ghaf.firewall.attack-mitigation.macIpSpoofing pins guest MACs from microvm.nix's microvm-tap-interfaces@ unit, which this configuration does not define";
          }
          {
            # Fail the build rather than silently cut a guest's IPv6.
            assertion = lib.all (vm: !((lib.ghaf.vm.getConfig vm).networking.enableIPv6 or false)) (
              lib.attrValues vms
            );
            message = "ghaf.firewall.attack-mitigation.macIpSpoofing drops IPv6 on the VM bridge and has no IPv6 source checks yet, so no guest may set networking.enableIPv6";
          }
        ];

        boot.kernelPatches = [
          {
            name = "ebtables-ip-match";
            patch = null;
            structuredExtraConfig = {
              BRIDGE_NF_EBTABLES = lib.kernel.module;
              BRIDGE_EBT_IP = lib.kernel.module;
            };
          }
        ];

        # PREROUTING, so a spoofed frame is dropped before the bridge learns from it.
        # Only IPv4 passes, and ARP where guests still need it: a VLAN tag would
        # otherwise hide a packet from the IP check.
        networking.firewall.extraCommands = mkAfter ''
          ${ebtables} -t nat -F PREROUTING
          ${macIpSpoofingRules}
          # ARP is exempt from the drop below only when arpSpoofing is off, as
          # guests then resolve addresses by ARP.
          ${lib.optionalString (
            !cfg.arpSpoofing.enable
          ) "${ebtables} -t nat -A PREROUTING -i tap-+ -p arp -j ACCEPT"}

          ${ebtables} -t nat -A PREROUTING -i tap-+ ! -p IPv4 -j DROP
        '';

        # Pin each guest's MAC to its tap so another guest cannot claim it.
        systemd.services = lib.mapAttrs' (
          name: host:
          lib.nameValuePair "microvm-tap-interfaces@${name}" {
            overrideStrategy = "asDropin";
            requires = [ "sys-subsystem-net-devices-${bridge}.device" ];
            after = [ "sys-subsystem-net-devices-${bridge}.device" ];
            serviceConfig.ExecStartPost = [
              "${iproute "ip"} link set tap-${name} master ${bridge}"
              "${iproute "bridge"} link set dev tap-${name} learning off flood off"
              "${iproute "bridge"} fdb replace ${host.mac} dev tap-${name} master static"
            ];
          }
        ) tapHosts;
      })
    ]
  );
}
