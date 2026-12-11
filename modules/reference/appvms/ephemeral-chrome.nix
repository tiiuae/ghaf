# SPDX-FileCopyrightText: 2022-2026 TII (SSRC) and the Ghaf contributors
# SPDX-License-Identifier: Apache-2.0
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.ghaf.reference.appvms.ephemeralChrome;
in
{
  _file = ./ephemeral-chrome.nix;

  options.ghaf.reference.appvms.ephemeralChrome.enable =
    lib.mkEnableOption "a manually started ephemeral Chrome AppVM";

  config = lib.mkIf (cfg.enable && config.ghaf.profiles.laptop-x86.enable or false) {
    ghaf.virtualization.microvm.guivm.applications = lib.optionals config.ghaf.givc.enable [
      {
        name = "ephemeral-browser";
        desktopName = "Ephemeral Browser";
        genericName = "Web Browser";
        description = "Disposable Chrome browser";
        categories = [
          "Network"
          "WebBrowser"
        ];
        icon = "web-browser";
        exec = "${lib.getExe' pkgs.givc-cli "givc-cli"} ${config.ghaf.givc.cliArgs} start vm ephem-vm";
      }
    ];
    ghaf.virtualization.vmConfig.appvms.ephem.vmm = "crosvm";
    ghaf.virtualization.microvm.appvm.vms.ephem = {
      enable = true;
      evaluatedConfig =
        (config.ghaf.profiles.laptop-x86.mkAppVm {
          name = "ephem";
          mem = 1536;
          vcpu = 2;
          balloonRatio = 0;
          borderColor = "#00CED1";
          vtpm.enable = false;
          ghafAudio.enable = true;
          persistentWaypipe.enable = false;
          packages = [ pkgs.google-chrome ];
          applications = [ ];
          extraModules = [
            {
              imports = [
                (
                  {
                    config,
                    lib,
                    pkgs,
                    modulesPath,
                    ...
                  }:
                  let
                    account = config.ghaf.users.appUser.name;
                    group = config.users.users.${account}.group;
                    dns = config.networking;
                    port = toString (config.ghaf.waypipe.waypipeBasePort + config.microvm.vsock.cid);
                  in
                  {
                    imports = [ (modulesPath + "/profiles/minimal.nix") ];
                    ghaf = {
                      users.admin.enable = false;
                      firewall.enable = lib.mkForce false;
                      firewall.kernel-modules.enable = false;
                      guest.kernel.ephemeral.enable = true;
                      storagevm.enable = lib.mkForce false;
                      virtualization.microvm.swap.enable = lib.mkForce false;
                      identity.vmHostNameExport.enable = lib.mkForce false;
                      locales.enable = lib.mkForce false;
                      systemd.enable = lib.mkForce false;
                      waypipe.serverSocketPath = lib.mkForce null;
                    };
                    microvm.shares = lib.mkForce [ ];
                    microvm.optimize.enable = lib.mkForce true;
                    microvm.crosvm.extraArgs = [ "--no-usb" ];
                    hardware.graphics.enable = lib.mkForce false;
                    environment.systemPackages = lib.mkForce [
                      pkgs.google-chrome
                      pkgs.waypipe
                      pkgs.bashInteractive
                      pkgs.coreutils
                      config.systemd.package
                    ];
                    boot.kernelParams = [
                      "TERM=dumb"
                      "SYSTEMD_DEFAULT_MOUNT_RATE_LIMIT_BURST=50"
                    ];
                    networking.resolvconf.enable = false;
                    environment.etc."resolv.conf".text = lib.concatLines (
                      lib.optional (dns.domain != null) "domain ${dns.domain}"
                      ++ lib.optional (dns.search != [ ]) "search ${lib.concatStringsSep " " dns.search}"
                      ++ map (ip: "nameserver ${ip}") dns.nameservers
                    );
                    environment.etc."opt/chrome/policies/managed/ephemeral.json".text = builtins.toJSON {
                      BackgroundModeEnabled = false;
                    };
                    environment.etc."ghaf/chrome".source = pkgs.writeShellScript "ephemeral-chrome" ''
                      exec ${lib.getExe pkgs.waypipe} --vsock -s ${port} --no-gpu --compress none server -- \
                        ${lib.getExe pkgs.google-chrome} --ozone-platform=wayland --disable-gpu \
                        --no-first-run --no-default-browser-check --password-store=basic
                    '';
                    boot.initrd = {
                      services.resolved.enable = false;
                      systemd = {
                        package = lib.mkForce (
                          pkgs.systemdMinimal.override {
                            withNetworkd = true;
                            withLibseccomp = true;
                          }
                        );
                        network = {
                          enable = true;
                          inherit (config.systemd.network) networks;
                        };
                        dbus.enable = false;
                        contents."/etc/sysctl.d/55-nixos-aslr-entropy.conf".source =
                          config.environment.etc."sysctl.d/55-nixos-aslr-entropy.conf".source;
                        contents."/etc/sysctl.d/60-nixos.conf".source =
                          config.environment.etc."sysctl.d/60-nixos.conf".source;
                        users.${account} = { };
                        groups.${group} = { };
                        # The switch-root cleanup isolates a target that stops networkd.
                        services.initrd-cleanup.enable = false;
                        services.initrd-switch-root.enable = false;
                        services.chrome = {
                          wantedBy = [ "initrd.target" ];
                          wants = [ "network-online.target" ];
                          after = [
                            "initrd-fs.target"
                            "network-online.target"
                          ];
                          before = [ "shutdown.target" ];
                          conflicts = [ "shutdown.target" ];
                          unitConfig = {
                            DefaultDependencies = false;
                            SuccessAction = "poweroff";
                            FailureAction = "poweroff";
                          };
                          environment = {
                            HOME = "/run/chrome";
                            XDG_RUNTIME_DIR = "/run/chrome";
                            PULSE_SERVER = config.ghaf.services.audio.client.remotePulseServerAddress;
                          };
                          serviceConfig = {
                            Type = "exec";
                            RootDirectory = "/sysroot";
                            MountAPIVFS = true;
                            TemporaryFileSystem = [
                              "/tmp:mode=1777,nodev,nosuid"
                              "/dev/shm:mode=1777,nodev,nosuid"
                            ];
                            BindReadOnlyPaths = [
                              "/etc/passwd"
                              "/etc/group"
                            ];
                            User = account;
                            RuntimeDirectory = "chrome";
                            RuntimeDirectoryMode = "0700";
                            ExecStart = "/etc/ghaf/chrome";
                          };
                        };
                      };
                    };
                    system.nixos-init.enable = true;
                    system.etc.overlay.enable = true;
                    system.nssModules = lib.mkForce [ ];
                    system.nssDatabases.hosts = lib.mkForce [
                      "files"
                      "dns"
                    ];
                    nix.enable = false;
                    users.allowNoPasswordLogin = true;
                    users.users.${account}.linger = lib.mkForce false;
                    services = {
                      dbus.enable = lib.mkForce false;
                      nscd.enable = false;
                      resolved.enable = false;
                      timesyncd.enable = false;
                    };
                    security.polkit.enable = lib.mkForce false;
                    security.sudo.enable = false;
                    systemd = {
                      oomd.enable = false;
                      services.linger-users.enable = false;
                      services.systemd-logind.enable = false;
                      services.systemd-user-sessions.enable = false;
                      services."getty@".enable = false;
                      services."serial-getty@".enable = false;
                    };
                  }
                )
              ];
            }
          ];
        }).extendModules
          {
            specialArgs.globalConfig = lib.recursiveUpdate config.ghaf.global-config {
              givc.enable = false;
              spire.enable = false;
              storage.encryption.enable = false;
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
    microvm.vms.ephem-vm.autostart = lib.mkForce false;
    systemd.services."microvm@ephem-vm".serviceConfig = {
      Restart = lib.mkForce "no";
      # This disposable guest has no logind to handle the ACPI power button.
      ExecStop = lib.mkForce [
        ""
        "-${lib.getExe config.microvm.vms.ephem-vm.evaluatedConfig.config.microvm.crosvm.package} stop ephem-vm.sock"
      ];
    };
  };
}
