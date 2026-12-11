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
  runtime = "/run/ephemeral-media";
  baseVm = config.ghaf.virtualization.microvm.appvm.enabledVms.ephemeral-media.evaluatedConfig;
  guest = baseVm.config;
  mediaCid = config.ghaf.networking.hosts.ephemeral-media-vm.cid;
  audioPort = 2100 + mediaCid;
  audioCid = config.ghaf.networking.hosts.audio-vm.cid;
  storage = "/persist/storagevm/ephemeral-media";
  runner =
    (baseVm.extendModules {
      modules = [
        {
          microvm.vsock.cid = lib.mkForce null;
          microvm.socket = lib.mkForce "crosvm.sock";
          microvm.extraArgsScript = toString (
            pkgs.writeShellScript "ephemeral-media-args" ''
              printf '%s\n' "--vsock $EPHEMERAL_MEDIA_CID --block ${storage}/$EPHEMERAL_MEDIA_CID/input.img,ro=true,id=ephemeral-input"
            ''
          );
        }
      ];
    }).config.microvm.runner.crosvm;
  sourceVms = lib.filterAttrs (
    _: vm:
    let
      guest = lib.ghaf.vm.getConfig vm;
    in
    guest != null && guest.ghaf.xdgitems.enable && guest.ghaf.givc.enable
  ) config.microvm.vms;
  sources = pkgs.writeText "ephemeral-media-sources.json" (
    builtins.toJSON (
      lib.listToAttrs (
        lib.mapAttrsToList (
          _name: vm:
          let
            source = lib.ghaf.vm.getConfig vm;
          in
          lib.nameValuePair (toString source.microvm.vsock.cid) {
            root = source.ghaf.xdgitems.xdgHostRoot;
            name = source.ghaf.storagevm.name;
          }
        ) sourceVms
      )
    )
  );
in
{
  _file = ./ephemeral-media.nix;

  options.ghaf.reference.appvms.ephemeralMedia = {
    enable = lib.mkEnableOption "disposable document, image, video and audio AppVM sessions";
  };

  config = lib.mkIf (cfg.enable && config.ghaf.profiles.laptop-x86.enable or false) {
    assertions = [
      {
        assertion = config.ghaf.virtualization.microvm.audiovm.enable;
        message = "Ephemeral media playback requires audio-vm.";
      }
    ];
    ghaf.virtualization.vmConfig.sysvms.audiovm.extraModules = [
      (
        { config, pkgs, ... }:
        {
          microvm.vsock.cid = audioCid;
          systemd.sockets.ephemeral-media-audio = {
            wantedBy = [ "sockets.target" ];
            listenStreams = [ "vsock::4714" ];
          };
          systemd.services.ephemeral-media-audio = {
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
        }
      )
    ];
    ghaf.virtualization.vmConfig.appvms.ephemeral-media.vmm = "crosvm";
    ghaf.virtualization.microvm.appvm.vms.ephemeral-media = {
      enable = true;
      evaluatedConfig =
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
    };

    microvm.vms.ephemeral-media-vm.autostart = lib.mkForce false;
    ghaf.virtualization.microvm.appvm.vms.ephemeral-media.extensions = [
      { microvm.kernelParams = [ "ghaf.media-audio-port=${toString audioPort}" ]; }
    ];

    systemd.tmpfiles.rules = [
      "d ${runtime} 0755 root root -"
      "d ${storage} 0751 root root -"
    ];
    systemd.sockets.ephemeral-media = {
      wantedBy = [ "sockets.target" ];
      listenStreams = [ "vsock::2300" ];
    };
    systemd.services = {
      ephemeral-media = {
        description = "Start a disposable media VM for each open request";
        requires = [ "ephemeral-media.socket" ];
        after = [ "systemd-tmpfiles-setup.service" ];
        unitConfig.RequiresMountsFor = [
          storage
        ]
        ++ lib.mapAttrsToList (_: vm: (lib.ghaf.vm.getConfig vm).ghaf.xdgitems.xdgHostRoot) sourceVms;
        path = [
          pkgs.e2fsprogs
          config.systemd.package
        ];
        preStart = ''
          rm -rf ${storage}/*
        '';
        serviceConfig = {
          ExecStart = "${lib.getExe' pkgs.ghaf-ephemeral-media "ghaf-ephemeral-media-broker"} ${storage} ${sources}";
          KillMode = "control-group";
          TimeoutStopSec = 90;
          UMask = "0022";
        };
      };
      "ephemeral-media-vm@" = {
        description = "Disposable media VM %i";
        bindsTo = [ "ephemeral-media.service" ];
        after = [ "ephemeral-media.service" ];
        environment.EPHEMERAL_MEDIA_CID = "%i";
        serviceConfig =
          (lib.filterAttrs (
            name: _:
            !(builtins.elem name [
              "ExecStart"
              "ExecStartPost"
              "ExecStop"
              "ExecStopPost"
              "WorkingDirectory"
              "Restart"
            ])
          ) config.systemd.services."microvm@".serviceConfig)
          // {
            ExecStart = "${runner}/bin/microvm-run";
            ExecStop = "-${lib.getExe guest.microvm.crosvm.package} stop ${runtime}/%i/crosvm.sock";
            ExecStopPost = "+${pkgs.writeShellScript "ephemeral-media-cleanup" ''
              rm -rf ${storage}/"$1"
            ''} %i";
            WorkingDirectory = "${runtime}/%i";
            RuntimeDirectory = "ephemeral-media/%i";
            RuntimeDirectoryMode = "0750";
            Restart = "no";
            TimeoutStopSec = 30;
          };
        unitConfig.CollectMode = "inactive-or-failed";
      };
      vsockproxy-ephemeral-media-vm.serviceConfig.ExecStart = lib.mkForce "${lib.getExe pkgs.vsockproxy} ${
        toString (guest.ghaf.waypipe.waypipeBasePort + mediaCid)
      } ${toString guest.ghaf.waypipe.guivmCid} ${
        toString (guest.ghaf.waypipe.waypipeBasePort + mediaCid)
      } 0";
      ephemeral-media-audio = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig = {
          ExecStart = "${lib.getExe pkgs.vsockproxy} ${toString audioPort} ${toString audioCid} 4714 0";
          Restart = "always";
          RestartSec = 1;
          DynamicUser = true;
          NoNewPrivileges = true;
        };
      };
    };
  };
}
