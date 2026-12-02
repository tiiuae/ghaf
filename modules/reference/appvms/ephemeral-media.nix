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
  waypipe = baseVm.config.ghaf.waypipe;
  slots = lib.genList (
    index:
    let
      name = if index == 0 then "ephemeral-media-vm" else "ephemeral-media-${toString (index + 1)}-vm";
    in
    {
      inherit name;
      worker = if index == 0 then "ephemeral-media" else "ephemeral-media-${toString (index + 1)}";
      cid = config.ghaf.networking.hosts.${name}.cid;
    }
  ) cfg.poolSize;
  extraSlots = lib.tail slots;
  slotRuntime = slot: "${runtime}/slots/${slot.name}";
  sourceVms = lib.filterAttrs (
    _: vm:
    let
      guest = lib.ghaf.vm.getConfig vm;
    in
    guest != null && guest.ghaf.xdgitems.enable && guest.ghaf.givc.enable
  ) config.microvm.vms;
  queuePaths = map (name: "${runtime}/inbox/${name}/ready") (lib.attrNames sourceVms);
  sourceUid =
    name:
    let
      users = (lib.ghaf.vm.getConfig sourceVms.${name}).ghaf.users;
    in
    toString (
      if users.appUser.enable then
        users.appUser.uid
      else if users.homedUser.enable then
        users.homedUser.uid
      else if users.adUsers.override.enable then
        users.adUsers.override.uid
      else
        1000
    );
in
{
  _file = ./ephemeral-media.nix;

  options.ghaf.reference.appvms.ephemeralMedia = {
    enable = lib.mkEnableOption "disposable PDF and image AppVM sessions";
    poolSize = lib.mkOption {
      type = lib.types.ints.positive;
      default = 3;
      description = "Maximum number of simultaneous disposable media VMs. Slots remain stopped until needed; requests wait when all slots are occupied.";
    };
  };

  config = lib.mkIf (cfg.enable && config.ghaf.profiles.laptop-x86.enable or false) {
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

    microvm.vms = lib.listToAttrs (
      map (
        slot:
        lib.nameValuePair slot.name {
          autostart = lib.mkForce false;
          evaluatedConfig = lib.mkForce (
            baseVm.extendModules {
              modules = [
                {
                  microvm.vsock.cid = lib.mkForce slot.cid;
                  microvm.socket = lib.mkForce "${slot.name}.sock";
                  microvm.crosvm.extraArgs = [
                    "--block"
                    "${slotRuntime slot}/input.img,ro=true,id=ephemeral-input"
                  ];
                }
              ];
            }
          );
        }
      ) slots
    );

    ghaf.hardware.definition.guivm.extraModules = [
      {
        systemd.user.services = lib.listToAttrs (
          map (
            slot:
            lib.nameValuePair "waypipe-${slot.name}" (
              waypipe.waypipeClientService
              // {
                serviceConfig = waypipe.waypipeClientService.serviceConfig // {
                  ExecStart = "${lib.getExe pkgs.waypipe} --compress none --no-gpu --vsock -s ${
                    toString (waypipe.waypipeBasePort + slot.cid)
                  } --title-prefix 'ephemeral-media · ' --secctx ephemeral-media ${lib.optionalString waypipe.waypipeBorder ''--border "#00CED1"''} client";
                };
              }
            )
          ) extraSlots
        );
      }
    ];

    fileSystems."${runtime}/inbox" = {
      device = "tmpfs";
      fsType = "tmpfs";
      options = [
        "mode=0755"
        "size=512M"
        "nr_inodes=4096"
        "nodev"
        "nosuid"
        "noexec"
      ];
    };
    systemd.tmpfiles.rules = [
      "d ${runtime} 0755 root root -"
      "d ${runtime}/slots 0755 root root -"
    ]
    ++ lib.concatMap (slot: [
      "d ${slotRuntime slot} 0750 root kvm -"
      "d ${slotRuntime slot}/jobs 0700 root root -"
    ]) slots
    ++ lib.concatMap (name: [
      "d ${runtime}/inbox/${name} 0755 root root -"
      "d ${runtime}/inbox/${name}/claimed 0700 root root -"
      "d ${runtime}/inbox/${name}/staging 0700 ${sourceUid name} users -"
      "d ${runtime}/inbox/${name}/ready 0700 ${sourceUid name} users -"
    ]) (lib.attrNames sourceVms);

    systemd.paths = lib.mkIf (queuePaths != [ ]) (
      lib.listToAttrs (
        map (
          slot:
          lib.nameValuePair slot.worker {
            wantedBy = [ "multi-user.target" ];
            pathConfig = {
              DirectoryNotEmpty = queuePaths;
              Unit = "${slot.worker}.service";
            };
          }
        ) slots
      )
    );
    systemd.services = lib.mkMerge [
      (lib.listToAttrs (
        map (
          slot:
          lib.nameValuePair "microvm@${slot.name}" {
            serviceConfig = {
              Restart = lib.mkForce "no";
              # The minimal guest has no logind to handle the ACPI power button.
              ExecStop = lib.mkForce [
                ""
                "-${lib.getExe baseVm.config.microvm.crosvm.package} stop ${slot.name}.sock"
              ];
            };
          }
        ) slots
      ))
      (lib.listToAttrs (
        map (
          slot:
          lib.nameValuePair "vsockproxy-${slot.name}" (
            waypipe.proxyService
            // {
              serviceConfig = waypipe.proxyService.serviceConfig // {
                ExecStart = "${lib.getExe pkgs.vsockproxy} ${
                  toString (waypipe.waypipeBasePort + slot.cid)
                } ${toString waypipe.guivmCid} ${
                  toString (waypipe.waypipeBasePort + slot.cid)
                } ${toString slot.cid}";
              };
            }
          )
        ) extraSlots
      ))
      (lib.listToAttrs (
        map (
          slot:
          lib.nameValuePair slot.worker {
            description = "Open documents in disposable media VM slot ${slot.name}";
            after = [ "systemd-tmpfiles-setup.service" ];
            path = [
              pkgs.e2fsprogs
              config.systemd.package
            ];
            unitConfig.RequiresMountsFor = "${runtime}/inbox";
            postStop = ''
              ${lib.getExe' config.systemd.package "systemctl"} stop microvm@${slot.name}.service
              rm -f ${slotRuntime slot}/input.img
              rm -rf ${slotRuntime slot}/jobs/job-*
              ${lib.concatMapStringsSep "\n" (
                name: "rm -rf ${runtime}/inbox/${name}/claimed/${slot.name}-job-*"
              ) (lib.attrNames sourceVms)}
            '';
            serviceConfig = {
              Type = "oneshot";
              ExecStart = "${lib.getExe pkgs.python3} ${./ephemeral-media/broker.py} ${slotRuntime slot} microvm@${slot.name}.service ${lib.escapeShellArgs queuePaths}";
              TimeoutStartSec = "infinity";
              TimeoutStopSec = 90;
              KillMode = "mixed";
              UMask = "0022";
            };
          }
        ) slots
      ))
    ];
  };
}
