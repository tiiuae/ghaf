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
  viewer = pkgs.writeShellScript "ephemeral-media-viewer" ''
    set -eu
    port=
    for arg in $(cat /proc/cmdline); do
      case "$arg" in ghaf.media-port=*) port="''${arg#*=}" ;; esac
    done
    [[ "$port" =~ ^[0-9]+$ ]]
    shopt -s nullglob
    pdf=(/media/input/pdf/*)
    image=(/media/input/image/*)
    if (( ''${#pdf[@]} == 1 && ''${#image[@]} == 0 )); then
      export ICED_BACKEND=tiny-skia
      command=(${lib.getExe pkgs.cosmic-reader} "''${pdf[0]}")
    elif (( ''${#image[@]} == 1 && ''${#pdf[@]} == 0 )); then
      command=(${lib.getExe pkgs.cosmic-viewer} "''${image[0]}")
    else
      exit 1
    fi
    exec ${lib.getExe pkgs.waypipe} --vsock -s "$port" --no-gpu --compress none server -- \
      ${pkgs.dbus}/bin/dbus-run-session --dbus-daemon=${pkgs.dbus}/bin/dbus-daemon -- \
      ${lib.getExe pkgs.python3} ${./wait-viewer.py} "''${command[@]}"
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
      "ghaf.media-port=${toString (config.ghaf.waypipe.waypipeBasePort + config.microvm.vsock.cid)}"
    ];
    crosvm.extraArgs = [ "--no-usb" ];
  };
  fonts.packages = [ pkgs.dejavu_fonts ];
  environment.systemPackages = lib.mkForce [
    pkgs.cosmic-reader
    pkgs.cosmic-viewer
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
  users.users.${config.ghaf.users.appUser.name}.linger = lib.mkForce false;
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
      "x-systemd.device-timeout=30s"
    ];
    noCheck = true;
  };
  systemd = {
    oomd.enable = false;
    services.linger-users.enable = false;
    services.systemd-logind.enable = false;
    services.systemd-user-sessions.enable = false;
    services."getty@".enable = false;
    services."serial-getty@".enable = false;
    services.media-viewer = {
      wantedBy = [ "multi-user.target" ];
      wants = [ "media-input.mount" ];
      after = [ "media-input.mount" ];
      unitConfig = {
        SuccessAction = "poweroff";
        FailureAction = "poweroff";
      };
      environment = {
        XDG_RUNTIME_DIR = "/run/media-viewer";
        LIBGL_ALWAYS_SOFTWARE = "1";
        RUST_LOG = "error";
      };
      serviceConfig = {
        Type = "exec";
        User = config.ghaf.users.appUser.name;
        RuntimeDirectory = "media-viewer";
        RuntimeDirectoryMode = "0700";
        ExecStart = "${viewer}";
      };
    };
  };
}
