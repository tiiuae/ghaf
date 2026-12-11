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
  account = config.ghaf.users.appUser.name;
  group = config.users.users.${account}.group;
  viewer = pkgs.writeShellScript "ephemeral-media-viewer" ''
    set -eu
    port=
    audioPort=
    for arg in $(< /proc/cmdline); do
      case "$arg" in
        ghaf.media-port=*) port="''${arg#*=}" ;;
        ghaf.media-audio-port=*) audioPort="''${arg#*=}" ;;
      esac
    done
    [[ "$port" =~ ^[0-9]+$ ]]
    shopt -s nullglob
    files=(/media/input/*/*)
    (( ''${#files[@]} == 1 ))
    case "''${files[0]}" in
      /media/input/pdf/*)
        export ICED_BACKEND=tiny-skia
        command=(${lib.getExe pkgs.cosmic-reader})
        ;;
      /media/input/image/*)
        command=(${lib.getExe pkgs.cosmic-viewer})
        ;;
      /media/input/video/*|/media/input/audio/*)
        [[ "$audioPort" =~ ^[0-9]+$ ]]
        # The initrd skips the usual /run/opengl-driver setup for Vulkan discovery.
        export ICED_BACKEND=wgpu WGPU_BACKEND=vulkan
        export VK_DRIVER_FILES=${pkgs.mesa}/share/vulkan/icd.d/lvp_icd.x86_64.json
        export PULSE_SERVER="unix:$XDG_RUNTIME_DIR/pulse"
        ${lib.getExe pkgs.socat} \
          UNIX-LISTEN:"$XDG_RUNTIME_DIR/pulse",fork,mode=0600 \
          VSOCK-CONNECT:2:"$audioPort" &
        audioPid=$!
        trap 'kill "$audioPid" 2>/dev/null || true' EXIT
        for ((attempt = 0; attempt < 100; attempt++)); do
          [[ -S "$XDG_RUNTIME_DIR/pulse" ]] && break
          kill -0 "$audioPid"
          ${pkgs.coreutils}/bin/sleep 0.02
        done
        [[ -S "$XDG_RUNTIME_DIR/pulse" ]]
        command=(${lib.getExe pkgs.cosmic-player})
        ;;
      *) exit 1 ;;
    esac
    ${lib.getExe pkgs.waypipe} --vsock -s "$port" --no-gpu --compress none server -- \
      ${pkgs.dbus}/bin/dbus-run-session --dbus-daemon=${pkgs.dbus}/bin/dbus-daemon -- \
      ${lib.getExe pkgs.python3} ${./wait-viewer.py} "''${command[@]}" "''${files[0]}"
  '';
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
    virtualization.microvm.vm-networking.enable = lib.mkForce false;
    identity.vmHostNameExport.enable = lib.mkForce false;
    locales.enable = lib.mkForce false;
    systemd.enable = lib.mkForce false;
    waypipe.serverSocketPath = lib.mkForce null;
  };
  networking.firewall.enable = false;
  networking.hostName = "ephemeral-media-vm";
  networking.enableIPv6 = false;
  networking.useDHCP = false;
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
    writableStoreOverlay = "/nix/.rw-store";
    # Slot-specific boot arguments must stay outside the shared system image.
    kernelParams = [
      "ghaf.media-port=${toString (config.ghaf.waypipe.waypipeBasePort + config.ghaf.waypipe.vmCid)}"
    ];
    crosvm.extraArgs = [ "--no-usb" ];
  };
  fonts.packages = with pkgs; [
    dejavu_fonts
    inter
    jetbrains-mono
    noto-fonts-color-emoji
  ];
  environment.etc."ghaf/media-viewer".source = viewer;
  environment.systemPackages = lib.mkForce [
    pkgs.cosmic-reader
    pkgs.cosmic-viewer
    pkgs.cosmic-player
    pkgs.waypipe
    pkgs.coreutils
    config.systemd.package
  ];
  boot.kernelParams = [
    "TERM=dumb"
    "systemd.show_status=false"
  ];
  system.nixos-init.enable = true;
  system.etc.overlay.enable = true;
  system.nssModules = lib.mkForce [ ];
  nix.enable = false;
  users.allowNoPasswordLogin = true;
  users.users.${account}.linger = lib.mkForce false;
  services = {
    dbus.enable = true;
    nscd.enable = false;
    resolved.enable = false;
    timesyncd.enable = false;
    openssh.enable = lib.mkForce false;
  };
  security.polkit.enable = lib.mkForce false;
  security.sudo.enable = false;

  fileSystems."/media/input" = {
    device = "/dev/disk/by-label/ephemeral-input";
    fsType = "ext4";
    options = [
      "ro"
      "noload"
      "nodev"
      "nosuid"
      "noexec"
      "nofail"
      "x-systemd.device-timeout=30s"
    ];
    neededForBoot = true;
    noCheck = true;
  };
  boot.initrd.systemd = {
    users.${account} = { };
    groups.${group} = { };
    services.initrd-switch-root.enable = false;
    services.media-viewer = {
      description = "Run ephemeral media viewer";
      wantedBy = [ "initrd-switch-root.target" ];
      wants = [ "sysroot-media-input.mount" ];
      after = [
        "initrd-switch-root.target"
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
        HOME = "/run/media-viewer";
        XDG_RUNTIME_DIR = "/run/media-viewer";
        LIBGL_ALWAYS_SOFTWARE = "1";
        RUST_LOG = "error";
      };
      serviceConfig = {
        Type = "exec";
        RootDirectory = "/sysroot";
        MountAPIVFS = true;
        TemporaryFileSystem = "/tmp:mode=1777,nodev,nosuid";
        BindReadOnlyPaths = [
          "/etc/passwd"
          "/etc/group"
        ];
        User = account;
        RuntimeDirectory = "media-viewer";
        RuntimeDirectoryMode = "0700";
        ExecStart = "/etc/ghaf/media-viewer";
      };
    };
  };
  systemd = {
    oomd.enable = false;
    services.linger-users.enable = false;
    services.systemd-logind.enable = false;
    services.systemd-user-sessions.enable = false;
    services."getty@".enable = false;
    services."serial-getty@".enable = false;
  };
}
