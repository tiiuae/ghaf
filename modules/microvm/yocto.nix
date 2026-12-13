# SPDX-FileCopyrightText: 2022-2026 TII (SSRC) and the Ghaf contributors
# SPDX-License-Identifier: Apache-2.0
{
  config,
  inputs,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.ghaf.virtualization.microvm.yocto;
  admin = lib.ghaf.vm.getConfig config.microvm.vms.admin-vm;
  inherit (admin.microvm) kernel;
  crosvm = lib.getExe' admin.microvm.crosvm.package "crosvm";
  inherit (config.ghaf.networking) hosts;
  # External guests have no NixOS VM config, so register their identity explicitly.
  guest = {
    ipv4 = "192.168.100.254";
    mac = "02:AD:00:00:00:FE";
    inherit (gateway) ipv4SubnetPrefixLength;
  };
  gateway = hosts.net-vm;
  tap = "tap-yocto-vm";
  ip = lib.getExe' pkgs.iproute2 "ip";
  ebtables = lib.getExe' config.ghaf.firewall.iptablesPackage "ebtables";
  data = "/persist/storagevm/img/yocto-vm.img";
  verified = cfg.verity.enable;
  verity = import ./yocto-verity.nix {
    inherit pkgs kernel;
    inherit (cfg) rootfs;
  };
  rootImage = if verified then verity.image else cfg.rootfs;
  managed = cfg.givc.enable;
  graphical = cfg.applications != [ ];
  graphics = import ./yocto-graphics.nix {
    inherit lib pkgs kernel;
    inherit (cfg) applications;
    guiCid = hosts.gui-vm.cid;
  };
  givcServices = lib.optionals managed (
    lib.unique (cfg.givc.services ++ [ "ghaf-crosvm-poweroff.service" ])
  );
  dependencies = [
    "microvm@net-vm.service"
  ]
  ++ lib.optionals managed [
    "microvm@admin-vm.service"
  ];
  adminHost = hosts.admin-vm;
  adminAddress = lib.head config.ghaf.givc.adminConfig.addresses;
  agentAddress = {
    name = "yocto-vm";
    addr = guest.ipv4;
    port = "9000";
    protocol = "tcp";
  };
  credentials = "${config.givc.tls.storagePath}/yocto-vm.img";
  agentImage = import ./yocto-givc.nix {
    inherit
      lib
      inputs
      adminAddress
      agentAddress
      ;
    pkgs = pkgs.buildPackages;
    services = givcServices;
    graphics = if graphical then graphics else null;
  };
  # Only accept a readiness message from the current Crosvm invocation.
  bootCheck = pkgs.writeShellApplication {
    name = "check-yocto-boot";
    runtimeInputs = with pkgs; [
      coreutils
      systemd
      gnugrep
    ];
    text = ''
      unit=microvm@yocto-vm.service
      id=$(systemctl show "$unit" -p InvocationID --value)
      [[ -n "$id" ]]
      for ((i=0; i<60; i++)); do
        systemctl is-active --quiet "$unit"
        if journalctl -b "_SYSTEMD_INVOCATION_ID=$id" --no-pager -o cat \
            | grep -F 'Ghaf Yocto guest ready on ' >/dev/null \
          ${lib.optionalString managed ''
            && timeout 3 ${pkgs.givc-cli}/bin/givc-cli ${
              lib.replaceString "/run" "/etc" config.ghaf.givc.cliArgs
            } \
              get-status yocto-vm givc-yocto-vm.service | grep -F 'active_state: "active"' >/dev/null \
          ''}
        then
          [[ "$(systemctl show "$unit" -p InvocationID --value)" == "$id" ]]
          exit 0
        fi
        sleep 1
      done
      exit 1
    '';
  };
  neighbor = host: {
    systemd.network.networks."10-${host.interfaceName}".extraConfig = lib.mkAfter ''
      [Neighbor]
      Address=${guest.ipv4}
      LinkLayerAddress=${guest.mac}
    '';
  };
  params = lib.concatStringsSep " " (
    [
      "console=ttyS0,115200 root=/dev/${if verified then "dm-0" else "vda"} rootwait ro"
      "ghaf.address=${guest.ipv4}/${toString guest.ipv4SubnetPrefixLength}"
      "ghaf.gateway=${gateway.ipv4}"
      "ghaf.gateway_mac=${gateway.mac}"
    ]
    ++ lib.optionals managed [
      "ghaf.admin=${adminAddress.addr}"
      "ghaf.admin_mac=${adminHost.mac}"
      "systemd.mount-extra=/dev/vdc:/run/givc:ext4:ro,nodev,nosuid,noexec"
      "systemd.mount-extra=/dev/vdd:/run/givc-agent:ext4:ro,nodev,nosuid${
        lib.optionalString (!graphical) ",noexec"
      }"
    ]
  );
  run = pkgs.writeShellScript "run-yocto-vm" ''
    set -eu
    export PATH=${
      lib.makeBinPath [
        pkgs.coreutils
        pkgs.e2fsprogs
      ]
    }
    umask 077
    if [ ! -e ${data} ]; then
      tmp=$(mktemp ${data}.XXXXXX)
      trap 'rm -f "$tmp"' EXIT
      truncate -s ${toString cfg.dataSize}M "$tmp"
      mkfs.ext4 -q -L yocto-data "$tmp"
      ln "$tmp" ${data}
      rm "$tmp"
      trap - EXIT
    fi
    rm -f power
    mkfifo -m 600 power
    # Orin guests can boot without an RTC. Seed systemd before the first TLS handshake.
    exec ${crosvm} run --disable-sandbox --no-balloon -m ${toString cfg.mem} -c ${toString cfg.vcpu} \
      --serial type=stdout --serial num=2,type=sink,stdin=true \
      ${lib.optionalString graphical "--vsock ${toString graphics.cid}"} \
      --net tap-name=${tap},mac=${guest.mac} \
      --block ${lib.escapeShellArg "${rootImage},ro=true"} --block ${data},ro=false \
      ${lib.optionalString managed "--block ${credentials},ro=true --block ${agentImage},ro=true"} \
      ${lib.optionalString verified "--initrd ${verity.initrd}/initrd"} \
      -p ${lib.escapeShellArg params}" systemd.clock_usec=$(date +%s%6N)" ${kernel}/Image <>power
  '';
  # Orin has no emulated ACPI power button. Request poweroff on ttyS1
  # and keep ExecStop alive until the guest has finished shutting down.
  shutdown = pkgs.writeShellScript "shutdown-yocto-vm" ''
    set -eu
    printf 'poweroff\n' <>power >&0
    # The Crosvm shutdown helper waits for the process itself when it calls us.
    while [ -n "''${MAINPID:-}" ] && kill -0 "$MAINPID" 2>/dev/null; do
      ${pkgs.coreutils}/bin/sleep 0.1
    done
  '';
  # Bind isolation to the tap lifetime so firewall reloads cannot accumulate rules.
  # Allow only GIVC traffic with AdminVM and keep all other traffic on NetVM.
  toAdmin = "FORWARD -i ${tap} -o tap-admin-vm -d ${adminHost.mac} -p IPv4 --ip-dst ${adminAddress.addr} --ip-proto tcp";
  fromAdmin = "FORWARD -i tap-admin-vm -o ${tap} -d ${guest.mac} -p IPv4 --ip-dst ${guest.ipv4} --ip-proto tcp";
  tapRules =
    lib.optionals managed [
      "${toAdmin} --ip-dport ${adminAddress.port} -j ACCEPT"
      "${toAdmin} --ip-sport ${agentAddress.port} --ip-dport 32768:60999 -j ACCEPT"
      "${fromAdmin} --ip-dport ${agentAddress.port} -j ACCEPT"
      "${fromAdmin} --ip-sport ${adminAddress.port} --ip-dport 32768:60999 -j ACCEPT"
    ]
    ++ [
      "INPUT -i ${tap} -j DROP"
      "OUTPUT -o ${tap} -j DROP"
      "FORWARD -o ${tap} ! -i tap-net-vm -j DROP"
      "FORWARD -i ${tap} ! -o tap-net-vm -j DROP"
      "FORWARD -i ${tap} ! -d ${gateway.mac} -j DROP"
      "FORWARD -i ${tap} -p IPv4 --ip-dst ${gateway.ipv4} -j ACCEPT"
      "FORWARD -i ${tap} -p IPv4 --ip-dst ${gateway.ipv4}/${toString gateway.ipv4SubnetPrefixLength} -j DROP"
    ];
  removeTapRules = lib.concatMapStringsSep "\n" (
    rule: "${ebtables} -D ${rule} 2>/dev/null || true"
  ) tapRules;
  tapUp = pkgs.writeShellScript "yocto-tap-up" ''
    set -eu
    if [ -e /sys/class/net/${tap} ]; then
      ${ip} link delete ${tap}
    fi
    # Clear stale rules after an interrupted start, before attaching the new tap.
    ${removeTapRules}
    ${lib.concatMapStringsSep "\n" (rule: "${ebtables} -A ${rule}") tapRules}
    ${ip} tuntap add name ${tap} mode tap user microvm vnet_hdr
    ${ip} link set ${tap} up
  '';
  tapDown = pkgs.writeShellScript "yocto-tap-down" ''
    set -eu
    ${ip} link delete ${tap}
    ${removeTapRules}
  '';
  runner =
    pkgs.runCommand "microvm-crosvm-yocto-vm"
      {
        passthru = {
          supportsNotifySocket = false;
          registerWithMachined = false;
        };
      }
      ''
        mkdir -p $out/bin $out/share/microvm
        ln -s ${run} $out/bin/microvm-run
        ln -s ${shutdown} $out/bin/microvm-shutdown
        ln -s ${tapUp} $out/bin/tap-up
        ln -s ${tapDown} $out/bin/tap-down
        echo ${tap} >$out/share/microvm/tap-interfaces
      '';
in
{
  options.ghaf.virtualization.microvm.yocto = {
    rootfs = lib.mkOption {
      type = lib.types.nullOr (
        lib.types.addCheck lib.types.path (
          path:
          builtins.isPath path
          || (
            lib.types.pathInStore.check path
            && builtins.hasContext (toString path)
            && !lib.hasInfix "," (toString path)
          )
        )
      );
      default = null;
      description = "Nix path or build output containing a read-only ARM64 Yocto ext4 image for the Orin AGX guest. Null disables the guest.";
    };
    applications = lib.mkOption {
      type = lib.types.listOf lib.types.ghafApplication;
      default = [ ];
      description = "Wayland applications on ghaf-image-graphical. Each exec is a guest executable without arguments.";
      example = [
        {
          name = "yocto-chime";
          desktopName = "Yocto Chime";
          exec = "/usr/bin/yocto-chime";
          icon = "audio-volume-high";
        }
      ];
    };
    verity.enable = lib.mkEnableOption "guest dm-verity rooted in the signed Ghaf A/B release";
    givc = {
      enable = lib.mkEnableOption "GIVC system VM management with mutual TLS and Cedar authorization";
      services = lib.mkOption {
        type = lib.types.listOf (lib.types.strMatching "[a-zA-Z0-9_@.-]+[.]service");
        default = [ "ghaf-guest.service" ];
        description = "System services AdminVM can manage in the Yocto guest.";
      };
    };
    mem = lib.mkOption {
      type = lib.types.ints.positive;
      default = 512;
      description = "Fixed guest RAM in MiB.";
    };
    vcpu = lib.mkOption {
      type = lib.types.ints.positive;
      default = 1;
      description = "Number of guest CPUs.";
    };
    dataSize = lib.mkOption {
      type = lib.types.ints.positive;
      default = 4096;
      description = "Initial size of the persistent /data disk in MiB. Existing disks are preserved.";
    };
  };

  config = lib.mkIf (cfg.rootfs != null) {
    assertions = [
      {
        assertion = graphical -> (managed && config.ghaf.virtualization.microvm.guivm.enable);
        message = "Yocto Wayland applications require GIVC and GUIVM.";
      }
      {
        assertion =
          graphical
          -> (
            lib.all (host: host.cid != graphics.cid) (lib.attrValues hosts)
            && lib.allUnique (map (app: app.name) cfg.applications)
          );
        message = "Yocto needs a unique vsock CID and unique application names.";
      }
      {
        assertion = lib.all (
          app:
          builtins.match "[a-z0-9][a-z0-9-]*" app.name != null
          && app.desktopName != ""
          && app.exec != null
          && builtins.match "/usr/bin/[a-zA-Z0-9_.+-]+" app.exec != null
        ) cfg.applications;
        message = "Each Yocto app needs a lower-case name, desktopName and one executable in /usr/bin.";
      }
      {
        assertion =
          verified
          -> (
            config.ghaf.hardware.nvidia.orin.secureboot.enable
            && config.ghaf.partitioning.verity.enable
            && config.ghaf.secureUpdate.enable
          );
        message = "Yocto dm-verity requires Ghaf Secure Boot and verified A/B updates.";
      }
      {
        assertion = pkgs.stdenv.hostPlatform.isAarch64 && config.ghaf.hardware.nvidia.orin.crosvm.enable;
        message = "The Yocto guest requires an Orin Crosvm host.";
      }
      {
        assertion =
          config.ghaf.virtualization.microvm.netvm.enable
          && !(hosts ? ids-vm)
          && config.ghaf.firewall.enable
          && config.networking.firewall.enable
          && config.ghaf.firewall.attack-mitigation.enable
          && config.ghaf.firewall.attack-mitigation.macIpSpoofing.enable
          && config.ghaf.firewall.attack-mitigation.arpSpoofing.enable;
        message = "Yocto requires a direct NetVM gateway and static ARP and MAC/IP filtering.";
      }
      {
        assertion = lib.all (
          host: host.ipv4 != guest.ipv4 && lib.toLower host.mac != lib.toLower guest.mac
        ) (lib.attrValues hosts);
        message = "Yocto tap address conflicts with another Ghaf host.";
      }
      {
        assertion =
          managed
          -> (
            config.ghaf.givc.enable
            && config.ghaf.givc.enableTls
            && config.ghaf.givc.accessControl.enable
            && config.ghaf.virtualization.microvm.adminvm.enable
          );
        message = "Yocto GIVC requires AdminVM, mutual TLS and access control.";
      }
    ];
    givc.tls.agents = lib.mkIf managed [ agentAddress ];
    givc.host.capabilities.vmServices.systemVms = lib.mkIf managed [ "microvm@yocto-vm.service" ];
    systemd.services.vsockproxy-yocto-vm = lib.mkIf graphical graphics.services.vsockproxy-yocto-vm;
    systemd.services.vsockproxy-yocto-audio = lib.mkIf graphical graphics.services.vsockproxy-yocto-audio;
    ghaf.virtualization.vmConfig.sysvms.guivm.extraModules = lib.mkIf graphical [ graphics.guiModule ];
    ghaf.virtualization.vmConfig.sysvms.netvm.extraModules = [ (neighbor gateway) ];
    ghaf.virtualization.vmConfig.sysvms.adminvm.extraModules = lib.mkIf managed [
      (neighbor adminHost)
      {
        givc.admin.services = [ "givc-yocto-vm.service" ];
        givc.admin.accessControl.adminRules = [
          {
            from = [ "yocto-vm" ];
            permittedRequests = [ "RegisterService" ];
          }
        ]
        ++ lib.optional graphical {
          from = [ "gui-vm" ];
          to = [ "yocto-vm" ];
          permittedRequests = [ "StartApplication" ];
        };
      }
    ];
    systemd.services."microvm@yocto-vm" = {
      after = dependencies ++ [ "firewall.service" ] ++ lib.optional managed "givc-key-setup.service";
      wants = dependencies;
      requires = [ "firewall.service" ] ++ lib.optional managed "givc-key-setup.service";
      unitConfig.RequiresMountsFor = "/persist/storagevm/img";
      serviceConfig.Slice = "system-appvms-yocto.slice";
    };
    microvm.vms.yocto-vm.evaluatedConfig = {
      external = {
        powerOffOnSuspend = true;
        inherit givcServices;
        bootCheck = lib.getExe bootCheck;
        networking = guest;
      };
      config = {
        microvm = {
          inherit (cfg) mem vcpu;
          declaredRunner = runner;
          hypervisor = "crosvm";
          shares = [ ];
        };
        system.build.toplevel = runner;
      };
    };
  };
}
