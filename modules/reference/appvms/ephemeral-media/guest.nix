# SPDX-FileCopyrightText: 2022-2026 TII (SSRC) and the Ghaf contributors
# SPDX-License-Identifier: Apache-2.0
{
  config,
  lib,
  pkgs,
  modulesPath,
  ...
}:
let
  cfg = config.ghaf.virtualization.ephemeralGuest;
  account = config.ghaf.users.appUser.name;
  group = config.users.users.${account}.group;
  viewer = pkgs.writeShellScript "ephemeral-media-viewer" ''
    set -eu
    shopt -s nullglob
    files=(/media/input/*/*)
    (( ''${#files[@]} == 1 ))
    case "''${files[0]}" in
      /media/input/pdf/*)
        export ICED_BACKEND=tiny-skia
        command=${lib.getExe pkgs.cosmic-reader}
        ;;
      /media/input/image/*)
        command=${lib.getExe pkgs.cosmic-viewer}
        ;;
      /media/input/video/*|/media/input/audio/*)
        for ((attempt = 0; attempt < 100; attempt++)); do
          [[ -S "$XDG_RUNTIME_DIR/pulse" ]] && break
          ${pkgs.coreutils}/bin/sleep 0.02
        done
        [[ -S "$XDG_RUNTIME_DIR/pulse" ]]
        # The initrd skips the usual /run/opengl-driver setup for Vulkan discovery.
        export ICED_BACKEND=wgpu WGPU_BACKEND=vulkan
        export VK_DRIVER_FILES=${pkgs.mesa}/share/vulkan/icd.d/lvp_icd.x86_64.json
        command=${lib.getExe pkgs.cosmic-player}
        ;;
      *) exit 1 ;;
    esac
    exec "$command" "''${files[0]}"
  '';
  launcher = pkgs.writeShellScript "ephemeral-launcher" ''
    set -eu
    read -ra kernelArgs < /proc/cmdline
    for arg in "''${kernelArgs[@]}"; do
      case "$arg" in ghaf.ephemeral_cid=*) cid="''${arg#*=}" ;; esac
    done
    [[ "''${cid:-}" =~ ^[0-9]+$ ]]
    if [[ -d /media/input/video || -d /media/input/audio ]]; then
      export PULSE_SERVER="unix:$XDG_RUNTIME_DIR/pulse"
      ${lib.getExe pkgs.socat} \
        UNIX-LISTEN:"$XDG_RUNTIME_DIR/pulse",fork,mode=0600 \
        VSOCK-CONNECT:2:$((cid + ${toString cfg.audioPortOffset})) &
      audioPid=$!
      trap 'kill "$audioPid" 2>/dev/null || true' EXIT
    fi
    ${pkgs.dbus}/bin/dbus-run-session --dbus-daemon=${pkgs.dbus}/bin/dbus-daemon -- \
      ${lib.getExe pkgs.waypipe} --oneshot --vsock -s "$cid" --no-gpu --compress none server -- /etc/ghaf/media-viewer
  '';
in
{
  imports = [ (modulesPath + "/profiles/minimal.nix") ];

  options.ghaf.virtualization.ephemeralGuest.audioPortOffset = lib.mkOption {
    type = lib.types.ints.positive;
    description = "Offset from the session CID to the host audio port.";
  };

  config = {
    fonts.packages = with pkgs; [
      dejavu_fonts
      inter
      jetbrains-mono
      noto-fonts-color-emoji
    ];
    environment.etc."ghaf/media-viewer".source = viewer;
    fileSystems."/media/input" = {
      device = "/dev/disk/by-label/ephemeral-input";
      fsType = "erofs";
      options = [
        "ro"
        "nodev"
        "nosuid"
        "noexec"
        "nofail"
        "x-systemd.device-timeout=30s"
      ];
      neededForBoot = true;
      noCheck = true;
    };
    ghaf = {
      users.admin.enable = false;
      firewall.enable = lib.mkForce false;
      firewall.kernel-modules.enable = false;
      guest.kernel.ephemeral.enable = true;
      storagevm.enable = lib.mkForce false;
      virtualization.microvm.swap.enable = lib.mkForce false;
      virtualization.microvm.vm-networking.enable = lib.mkForce false;
      identity.vmHostNameExport.enable = lib.mkForce false;
      locales.enable = lib.mkForce false;
      systemd.enable = lib.mkForce false;
      waypipe.serverSocketPath = lib.mkForce null;
    };
    microvm = {
      shares = lib.mkForce [ ];
      volumes = lib.mkForce [ ];
      interfaces = lib.mkForce [ ];
      optimize.enable = lib.mkForce true;
      storeDiskDirect = false;
      storeDiskErofsFlags = lib.mkForce [
        "-zlz4"
        "--workers=2"
      ];
      writableStoreOverlay = null;
      crosvm.extraArgs = [ "--no-usb" ];
    };
    hardware.graphics.enable = lib.mkForce false;
    environment.systemPackages = lib.mkForce [
      pkgs.cosmic-reader
      pkgs.cosmic-viewer
      pkgs.cosmic-player
      pkgs.waypipe
      pkgs.bashInteractive
      pkgs.coreutils
      config.systemd.package
    ];
    environment.etc."ghaf/ephemeral-application".source = launcher;
    networking = {
      hostName = "${config.ghaf.appvm.vmDef.name}-vm";
      enableIPv6 = false;
      useDHCP = false;
      resolvconf.enable = false;
    };
    boot.kernelParams = [
      "TERM=dumb"
      "systemd.show_status=false"
    ];
    boot.initrd = {
      services.lvm.enable = false;
      services.resolved.enable = false;
      systemd = {
        package = lib.mkForce (
          pkgs.systemdMinimal.override {
            withNetworkd = false;
            withLibseccomp = true;
          }
        );
        dbus.enable = false;
        # Immutable guest stores need neither filesystem repair nor volume tooling.
        initrdBin = lib.mkForce [
          pkgs.coreutils
          pkgs.bashNonInteractive
          config.boot.initrd.systemd.package
          config.boot.initrd.systemd.package.kmod
        ];
        suppressedUnits = [ "systemd-bsod.service" ];
        suppressedStorePaths = [ "${config.boot.initrd.systemd.package}/lib/systemd/systemd-bsod" ];
        contents."/etc/sysctl.d/55-nixos-aslr-entropy.conf".source =
          config.environment.etc."sysctl.d/55-nixos-aslr-entropy.conf".source;
        contents."/etc/sysctl.d/60-nixos.conf".source =
          config.environment.etc."sysctl.d/60-nixos.conf".source;
        users.${account} = { };
        groups.${group} = { };
        services.initrd-cleanup.enable = false;
        services.initrd-switch-root.enable = false;
        services.ephemeral-application = {
          wantedBy = [ "initrd.target" ];
          wants = [ "sysroot-media-input.mount" ];
          after = [
            "initrd-fs.target"
            "sysroot-media-input.mount"
          ];
          before = [ "shutdown.target" ];
          conflicts = [ "shutdown.target" ];
          unitConfig = {
            DefaultDependencies = false;
            SuccessAction = "poweroff";
            FailureAction = "poweroff";
          };
          environment = {
            HOME = "/run/ephemeral";
            XDG_RUNTIME_DIR = "/run/ephemeral";
            LIBGL_ALWAYS_SOFTWARE = "1";
            RUST_LOG = "error";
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
            RuntimeDirectory = "ephemeral";
            RuntimeDirectoryMode = "0700";
            ExecStart = "/etc/ghaf/ephemeral-application";
          };
        };
      };
    };
    system.nixos-init.enable = true;
    system.etc.overlay = {
      enable = true;
      mutable = false;
    };
    system.nssModules = lib.mkForce [ ];
    system.nssDatabases.hosts = lib.mkForce [
      "files"
    ];
    nix.enable = false;
    users.allowNoPasswordLogin = true;
    users.users.${account}.linger = lib.mkForce false;
    services = {
      userborn.passwordFilesLocation = lib.mkForce "/var/lib/nixos";
      dbus.enable = true;
      nscd.enable = false;
      resolved.enable = false;
      timesyncd.enable = false;
      openssh.enable = lib.mkForce false;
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
  };
}
