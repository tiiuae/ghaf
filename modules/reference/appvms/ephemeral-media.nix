# SPDX-FileCopyrightText: 2022-2026 TII (SSRC) and the Ghaf contributors
# SPDX-License-Identifier: Apache-2.0
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.ghaf.reference.appvms.ephemeralMedia;
  inherit (cfg) stagingDirectory;
  storage = "/persist/storagevm/ephemeral-vms";
  runtime = "/run/ephemeral-vms";
  cids = [
    6000
    6001
    6002
  ];
  audioPortOffset = 100;
  hosts = config.ghaf.networking.hosts;
  hostName = config.networking.hostName;
  waypipePort = vm.config.ghaf.waypipe.waypipeBasePort + hosts.ephemeral-media-vm.cid;
  openMedia = lib.getExe pkgs.ghaf-ephemeral-vm;
  fileLimit = if cfg.maxFileSizeBytes == null then "unlimited" else toString cfg.maxFileSizeBytes;
  mkProxy = localPort: remoteCid: remotePort: cid: {
    unitConfig.StopWhenUnneeded = true;
    serviceConfig = {
      Type = "exec";
      ExecStart = "${lib.getExe pkgs.vsockproxy} ${toString localPort} ${toString remoteCid} ${toString remotePort} ${toString cid}";
      DynamicUser = true;
      NoNewPrivileges = true;
    };
  };
  sourceVms = lib.filterAttrs (
    _: vm:
    let
      guest = lib.ghaf.vm.getConfig vm;
    in
    guest != null && guest.ghaf.xdgitems.enable
  ) config.microvm.vms;
  applications = lib.mapAttrsToList (
    _: vm:
    let
      source = lib.ghaf.vm.getConfig vm;
    in
    {
      name = "open-media-${source.networking.hostName}";
      command = "${openMedia} start ${runtime} ${lib.concatStringsSep "," (map toString cids)} ${runner}/bin/microvm-run ${source.ghaf.xdgitems.xdgHostRoot} ${source.ghaf.storagevm.name}";
      args = [ "file" ];
      directories = map (path: "${path}/") source.ghaf.xdgitems.xdgHostPaths;
    }
  ) sourceVms;
  vm =
    (config.ghaf.profiles.laptop-x86.mkAppVm {
      name = "ephemeral-media";
      mem = 1024;
      vcpu = 2;
      balloonRatio = 0;
      borderColor = "#00CED1";
      vtpm.enable = false;
      persistentWaypipe.enable = false;
      applications = [ ];
      extraModules = [
        {
          imports = [ ./ephemeral-media/guest.nix ];
          ghaf.virtualization.ephemeralGuest = { inherit audioPortOffset; };
        }
      ];
    }).extendModules
      {
        specialArgs.globalConfig = lib.recursiveUpdate config.ghaf.global-config {
          givc.enable = false;
          spire.enable = false;
          storage.encryption.enable = false;
          storage.storeOnDisk.enable = true;
          logging.enable = false;
          theming.enable = false;
          nix.enable = false;
          debug.enable = false;
          release.enable = true;
          development.debug.tools.enable = false;
          security.audit.enable = false;
          security.ssh.debug.enable = false;
          security.ssh.release.enable = false;
        };
      };
  runner =
    (vm.extendModules {
      modules = [
        {
          microvm.vsock.cid = lib.mkForce null;
          microvm.socket = lib.mkForce "crosvm.sock";
          microvm.extraArgsScript = toString (
            pkgs.writeShellScript "ephemeral-media-args" ''
              printf '%s\n' "--vsock $EPHEMERAL_VM_CID"
              printf '%s\n' "--params=ghaf.ephemeral_cid=$EPHEMERAL_VM_CID"
              printf '%s\n' "--block ${storage}/$EPHEMERAL_VM_CID/input.img,ro=true,id=ephemeral-input"
            ''
          );
        }
      ];
    }).config.microvm.runner.crosvm;
in
{
  _file = ./ephemeral-media.nix;
  options.ghaf.reference.appvms.ephemeralMedia = {
    enable = lib.mkEnableOption "disposable document, image, video and audio AppVM sessions";
    maxFileSizeBytes = lib.mkOption {
      type = lib.types.nullOr lib.types.ints.positive;
      default = 512 * 1024 * 1024;
      description = "Maximum size of a disposable media input in bytes, or null to apply only the shared staging quota.";
    };
    stagingMaxBytes = lib.mkOption {
      type = lib.types.ints.positive;
      default = 2 * 1024 * 1024 * 1024;
      description = "Total space available for staging disposable media inputs, in bytes.";
    };
    stagingDirectory = lib.mkOption {
      type = lib.types.str;
      default = "/run/ephemeral-media-staging";
      readOnly = true;
      internal = true;
      description = "Host directory shared with VMs that stage disposable media inputs.";
    };
  };

  config = lib.mkIf (cfg.enable && config.ghaf.profiles.laptop-x86.enable or false) {
    assertions = [
      {
        assertion = cfg.maxFileSizeBytes == null || cfg.maxFileSizeBytes <= cfg.stagingMaxBytes;
        message = "Ephemeral media maxFileSizeBytes must not exceed stagingMaxBytes.";
      }
      {
        assertion =
          config.givc.host.enable
          && config.givc.host.network.tls.enable
          && config.givc.host.accessControl.enable;
        message = "Ephemeral media requires the GIVC host agent with TLS and access control.";
      }
      {
        assertion = config.ghaf.virtualization.microvm.audiovm.enable;
        message = "Ephemeral media requires audio-vm.";
      }
      {
        assertion = lib.all (host: !(lib.elem (host.cid or null) cids)) (lib.attrValues hosts);
        message = "The ephemeral media CID pool overlaps with the configured networking hosts.";
      }
      {
        assertion = lib.all (
          source: (lib.ghaf.vm.getConfig source).ghaf.xdgitems.xdgHostRoot == stagingDirectory
        ) (lib.attrValues sourceVms);
        message = "Ephemeral media source VMs must use the quota-limited XDG staging directory.";
      }
    ];
    fileSystems.${stagingDirectory} = {
      device = "tmpfs";
      fsType = "tmpfs";
      options = [
        "mode=0755"
        "nodev"
        "nosuid"
        "noexec"
        "size=${toString cfg.stagingMaxBytes}"
        "nr_inodes=8192"
      ];
    };
    systemd.tmpfiles.rules = [
      "d ${runtime} 0755 root root -"
      "D! ${storage} 0751 root root -"
    ];
    givc.host.capabilities.applications = applications;
    systemd.timers.clean-ephemeral-media-staging = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "1min";
        OnUnitInactiveSec = "1min";
        AccuracySec = "1s";
      };
    };
    ghaf.virtualization.vmConfig.sysvms.adminvm.extraModules = [
      (
        {
          config,
          lib,
          pkgs,
          ...
        }:
        {
          nixpkgs.overlays = [
            (_final: prev: {
              givc-admin = prev.givc-admin.overrideAttrs (old: {
                patches = (old.patches or [ ]) ++ [ ./ephemeral-media/givc-unique-application-instances.patch ];
              });
            })
          ];
          assertions = [
            {
              assertion = config.givc.admin.accessControl.enable;
              message = "Ephemeral media requires GIVC access control.";
            }
          ];
          systemd.services.givc-admin.environment.CEDAR_FILE = lib.mkForce (
            pkgs.runCommand "ephemeral-media-acl.cedar" { } ''
              cat ${config.environment.etc."givc-admin-acl/rules.cedar".source} > "$out"
              cat >> "$out" <<'EOF'
              ${lib.concatMapStrings (app: ''
                permit (
                  principal == Source::"${lib.removePrefix "open-media-" app.name}",
                  action,
                  resource == Module::"admin"
                ) when {
                  action == Command::"StartApplication" &&
                  context has VmName && context.VmName == "${hostName}" &&
                  context has AppName && context.AppName == "${app.name}"
                };
              '') applications}
              EOF
            ''
          );
        }
      )
    ];
    systemd.services = {
      clean-ephemeral-media-staging = {
        after = [ "systemd-tmpfiles-setup.service" ];
        unitConfig.RequiresMountsFor = stagingDirectory;
        serviceConfig = {
          Type = "oneshot";
          ExecStart = "${config.systemd.package}/bin/systemd-tmpfiles --clean --prefix=${stagingDirectory}";
        };
      };
      "open-media-" = {
        overrideStrategy = "asDropin";
        path = [ config.systemd.package ];
        unitConfig.CollectMode = "inactive-or-failed";
        # GIVC waits for the start job, which must include the broker's result.
        serviceConfig.Type = "oneshot";
      };
      "ephemeral-media-" = {
        overrideStrategy = "asDropin";
        path = [ pkgs.e2fsprogs ];
        requires = [
          "ephemeral-waypipe-proxy@%j.service"
          "ephemeral-audio-proxy@%j.service"
        ];
        after = [
          "systemd-tmpfiles-setup.service"
          "ephemeral-waypipe-proxy@%j.service"
          "ephemeral-audio-proxy@%j.service"
        ];
        environment.EPHEMERAL_VM_CID = "%j";
        serviceConfig =
          (lib.filterAttrs (
            name: _:
            !(builtins.elem name [
              "ExecStart"
              "ExecStartPre"
              "ExecStartPost"
              "ExecStop"
              "ExecStopPost"
              "WorkingDirectory"
              "Restart"
            ])
          ) config.systemd.services."microvm@".serviceConfig)
          // {
            Type = "exec";
            ExecStartPre = "+${openMedia} prepare ${storage}/%j ${fileLimit} \${EPHEMERAL_XDG_ROOT} \${EPHEMERAL_SOURCE} \${EPHEMERAL_FILE}";
            ExecStop = "-${lib.getExe vm.config.microvm.crosvm.package} stop ${runtime}/%j/crosvm.sock";
            ExecStopPost = "+${pkgs.coreutils}/bin/rm -rf -- ${storage}/%j";
            WorkingDirectory = "${runtime}/%j";
            RuntimeDirectory = "ephemeral-vms/%j";
            RuntimeDirectoryMode = "0750";
            SyslogIdentifier = "ephemeral-media-%j";
            Restart = "no";
            TimeoutStopSec = 30;
          };
      };
      "microvm@ephemeral-media-vm" = {
        enable = false;
        # Mask the instance itself, not the drop-in inherited from microvm.nix.
        overrideStrategy = lib.mkForce "asDropinIfExists";
      };
      vsockproxy-ephemeral-media-vm.enable = lib.mkForce false;
    }
    // lib.mergeAttrsList (
      map (cid: {
        "ephemeral-waypipe-proxy@${toString cid}" = mkProxy cid hosts.gui-vm.cid waypipePort cid;
        "ephemeral-audio-proxy@${toString cid}" = mkProxy (
          cid + audioPortOffset
        ) hosts.audio-vm.cid 4714 cid;
      }) cids
    );
    ghaf.virtualization.vmConfig.sysvms.audiovm.extraModules = [
      ({ config, pkgs, ... }: {
        microvm.vsock.cid = hosts.audio-vm.cid;
        systemd.sockets.ephemeral-audio = {
          wantedBy = [ "sockets.target" ];
          listenStreams = [ "vsock::4714" ];
        };
        systemd.services.ephemeral-audio = {
          requires = [ "pipewire-pulse.service" ];
          after = [ "pipewire-pulse.service" ];
          serviceConfig = {
            ExecStart = "${pkgs.systemd}/lib/systemd/systemd-socket-proxyd 127.0.0.1:${toString config.ghaf.services.audio.server.pulseaudioTcpPort}";
            DynamicUser = true;
            NoNewPrivileges = true;
            RestrictAddressFamilies = [
              "AF_INET"
              "AF_VSOCK"
              "AF_UNIX"
            ];
          };
        };
      })
    ];
    ghaf.virtualization.vmConfig.appvms.ephemeral-media.vmm = "crosvm";
    ghaf.virtualization.microvm.appvm.vms.ephemeral-media = {
      enable = true;
      evaluatedConfig = vm;
    };
    microvm.vms.ephemeral-media-vm.autostart = lib.mkForce false;
  };
}
