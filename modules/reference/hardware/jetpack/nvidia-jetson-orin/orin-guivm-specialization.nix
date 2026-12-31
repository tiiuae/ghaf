# SPDX-FileCopyrightText: 2022-2026 TII (SSRC) and the Ghaf contributors
# SPDX-License-Identifier: Apache-2.0
# AArch64 specialization of the generic gui-vm desktop.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  isCrosvm = config.microvm.hypervisor == "crosvm";
  virt-support = pkgs.nvidia-jetpack.orinVirtualizationSupport;
  cosmicPreload = "${virt-support.gbmNoModifiersShim}/lib/gbm-nomod-shim.so";
  waitForDisplay = pkgs.callPackage ../../../../desktop/graphics/cosmic/wait-for-display.nix { };
in
{
  _file = ./orin-guivm-specialization.nix;

  config = {
    nixpkgs.hostPlatform = lib.mkForce "aarch64-linux";

    # Handle unusable EGLDevice enumeration and missed DMA-BUF fence wakeups.
    nixpkgs.overlays = [
      (_final: prev: {
        cosmic-comp = prev.cosmic-comp.overrideAttrs (o: {
          patches = (o.patches or [ ]) ++ [
            ./cosmic-comp-egl-device-optional.patch
            ./cosmic-comp-tegra-dmabuf-fence-poll.patch
          ];
        });
        mesa-demos = prev.mesa-demos.overrideAttrs (o: {
          patches = (o.patches or [ ]) ++ [
            ./mesa-demos-wayland-shared-fd-nonblocking.patch
          ];
        });
      })
    ];

    microvm.vcpu = lib.mkForce 4;

    # system76-power requires DMI identity, which Orin guests do not expose.
    hardware.system76.power-daemon.enable = false;

    ghaf.services.power-manager = lib.mkIf isCrosvm {
      enable = true;
      suspend.enable = false;
      gui = {
        gpuSuspend = false;
        fakeDisplaySuspend = false;
      };
    };

    # Run the relay while networking and GIVC are still available during shutdown.
    systemd.services.gui-shutdown-interceptor = lib.mkIf isCrosvm {
      wantedBy = lib.mkForce [ "multi-user.target" ];
      after = [
        "network.target"
        "givc-gui-vm.service"
        "ghaf-crosvm-poweroff.service"
      ];
      unitConfig.DefaultDependencies = lib.mkForce true;
      serviceConfig = {
        ExecStart = lib.mkForce "${pkgs.coreutils}/bin/true";
        RemainAfterExit = true;
        TimeoutSec = lib.mkForce 20;
        ExecStop = lib.mkForce (
          pkgs.writeShellScript "relay-orin-power-action" ''
            [ ! -d /run/ghaf-crosvm-poweroff ] || exit 0
            jobs=$(${pkgs.systemd}/bin/systemctl list-jobs --no-legend)
            action=
            case "$jobs" in
              *reboot.target*start*) action=reboot ;;
              *poweroff.target*start*) action=poweroff ;;
              *) exit 0 ;;
            esac
            ${pkgs.coreutils}/bin/timeout 15 ${pkgs.givc-cli}/bin/givc-cli ${
              lib.replaceStrings [ "/run" ] [ "/etc" ] config.ghaf.givc.cliArgs
            } "$action"
          ''
        );
      };
    };
    # systemd removes this marker if the host-requested shutdown service fails.
    systemd.services.ghaf-crosvm-poweroff = lib.mkIf isCrosvm {
      serviceConfig = {
        RuntimeDirectory = "ghaf-crosvm-poweroff";
        RemainAfterExit = true;
      };
    };

    # gpu-screen-recorder is x86_64-only.
    ghaf.graphics.cosmic.screenRecorder.enable = lib.mkForce false;

    # cosmic-greeter 1.1.0 passes an empty password to PAM when unlocking.
    ghaf.graphics.cosmic.idleManagement.enable = lib.mkForce false;

    # COSMIC prepends /dev/dri/ and therefore requires a bare render-node name.
    ghaf.graphics.cosmic.renderDevice = lib.mkForce null;
    systemd.services.greetd.environment.COSMIC_RENDER_DEVICE = "renderD129";
    environment.sessionVariables.COSMIC_RENDER_DEVICE = "renderD129";
    systemd.services.greetd.environment.COSMIC_EGL_RENDER_DEVICE = "renderD129";
    environment.sessionVariables.COSMIC_EGL_RENDER_DEVICE = "renderD129";
    systemd.services.greetd.environment.RUST_LOG = lib.mkForce "error";
    # A headless Orin greeter exits and recreates its user bus on every restart.
    services.greetd.settings.default_session.command =
      lib.mkForce ''${lib.getExe waitForDisplay} /sys/class/drm ${lib.getExe' pkgs.coreutils "env"} XCURSOR_THEME="''${XCURSOR_THEME:-Pop}" ${lib.getExe' config.services.displayManager.cosmic-greeter.package "cosmic-greeter-start"}'';
    environment.sessionVariables.RUST_LOG = lib.mkForce "error";

    systemd.services.greetd.environment.COSMIC_POLL_DMABUF_FENCES = "1";
    environment.sessionVariables.COSMIC_POLL_DMABUF_FENCES = "1";

    # The guest has no fbcon, so seat activation must not wait for a VT switch.
    services.seatd.enable = true;
    systemd.services.seatd.environment.SEATD_VTBOUND = "0";
    environment.sessionVariables.LIBSEAT_BACKEND = "seatd";

    # Prevent tty1 from also consuming evdev-delivered keystrokes.
    systemd.services.greetd.serviceConfig.ExecStartPre = [
      "${pkgs.kbd}/bin/kbd_mode -f -d -C /dev/tty1"
    ];
    systemd.services.greetd.serviceConfig.ExecStopPost = [
      "${pkgs.kbd}/bin/kbd_mode -f -u -C /dev/tty1"
    ];
    users.users.cosmic-greeter.extraGroups = [ "seat" ];
    users.users.ghaf.extraGroups = [
      "seat"
      "video"
      # GIVC credentials under /run/givc are root:users 0750.
      "users"
    ];

    # Let pam_unix prompt when cosmic-greeter has no existing token.
    security.pam.services.cosmic-greeter.rules.auth.unix.settings.use_first_pass = lib.mkForce false;

    # The interactive tty1 provisioner would block greetd on this fbcon-less guest.
    ghaf.services.user-provisioning.enable = lib.mkForce false;

    systemd.services.greetd.environment.LD_PRELOAD = cosmicPreload;
    environment.sessionVariables.LD_PRELOAD = cosmicPreload;

    # Expose GPU nodes to the video group and keep connector-less host1x off seat0.
    services.udev.extraRules = ''
      KERNEL=="nvmap", GROUP="video", MODE="0660"
      KERNEL=="nvhost-*", GROUP="video", MODE="0660"
      KERNEL=="nvgpu*", GROUP="video", MODE="0660"
      ENV{DEVNAME}=="/dev/nvgpu/*", GROUP="video", MODE="0660"
      SUBSYSTEM=="drm", DEVPATH=="*/66010000.host1x/*", ENV{ID_SEAT}="seat-unused"
      SUBSYSTEM=="input", ENV{ID_INPUT}=="1", TAG+="uaccess"
    '';
  };
}
