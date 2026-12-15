# SPDX-FileCopyrightText: 2022-2026 TII (SSRC) and the Ghaf contributors
# SPDX-License-Identifier: Apache-2.0
{
  pkgs,
  lib,
  kernel,
  applications,
  guiCid,
}:
let
  cid = 254;
  audioPort = 2200 + cid;
  color = "#18A5A1";
  connection = import ./common/waypipe-connection.nix {
    inherit pkgs lib;
    cfg = {
      vm.name = "yocto";
      vmCid = cid;
      guivmCid = guiCid;
      serverSocketPath = null;
      waypipeBorder = false;
    };
  };
  modules = pkgs.makeModulesClosure {
    kernel = kernel.modules;
    rootModules = [ "vmw_vsock_virtio_transport" ];
    firmware = pkgs.buildPackages.emptyDirectory;
  };
in
{
  inherit cid;
  services = {
    vsockproxy-yocto-vm = connection.proxy connection.waypipePort;
    vsockproxy-yocto-audio = connection.proxy audioPort;
  };

  manifest = map (app: {
    inherit (app) name;
    command = "/usr/bin/ghaf-run-waypipe ${toString connection.waypipePort} ${app.exec}";
  }) applications;

  # Use Yocto's dynamic loader and libraries. Only the matching Waypipe
  # executable and the guest kernel's vsock modules go on the config disk.
  install = ''
    cp -rL ${modules}/lib config/
    install -m755 ${lib.getExe pkgs.waypipe} config/waypipe
    ${pkgs.buildPackages.patchelf}/bin/patchelf --remove-rpath \
      --set-interpreter /lib/ld-linux-aarch64.so.1 config/waypipe
    cat >config/alsa.conf <<'ALSA'
    </usr/share/alsa/alsa.conf>
    pcm.!default {
      type plug
      slave {
        pcm {
          type file
          slave.pcm "null"
          file "|/usr/bin/socat -u - VSOCK-CONNECT:2:${toString audioPort}"
          format "raw"
        }
        channels 2
        rate 48000
        format S16_LE
      }
    }
    ALSA
  '';

  guiModule =
    { config, pkgs, ... }:
    {
      ghaf.graphics = {
        launchers = map (
          app:
          app
          // {
            vm = "yocto-vm";
            exec = "${pkgs.givc-cli}/bin/givc-cli ${config.ghaf.givc.cliArgs} start app --vm yocto-vm ${app.name}";
          }
        ) applications;
        launcherVmIcons.yocto.color = color;
        cosmic.securityContext.rules = [
          {
            identifier = "yocto";
            inherit color;
          }
        ];
      };
      systemd.user.services.waypipe-yocto-vm = connection.waypipeClientService;
      # Keep the PipeWire control socket and capture devices private to GUIVM.
      systemd.user.sockets.yocto-audio = {
        partOf = [ "ghaf-session.target" ];
        wantedBy = [ "ghaf-session.target" ];
        socketConfig = {
          ListenStream = "vsock::${toString audioPort}";
          Accept = true;
          MaxConnections = 4;
        };
      };
      systemd.user.services."yocto-audio@" = {
        partOf = [ "ghaf-session.target" ];
        serviceConfig = {
          StandardInput = "socket";
          ExecStart = "${pkgs.pipewire}/bin/pw-cat --playback --raw --rate 48000 --channels 2 --format s16 -";
        };
      };
    };
}
