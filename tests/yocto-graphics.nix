# SPDX-FileCopyrightText: 2022-2026 TII (SSRC) and the Ghaf contributors
# SPDX-License-Identifier: Apache-2.0
{
  self,
  pkgs,
  lib,
}:
let
  host =
    (self.nixosConfigurations.nvidia-jetson-orin-agx-debug-from-x86_64.extendModules {
      modules = [
        {
          ghaf.virtualization.microvm.yocto = {
            rootfs = pkgs.runCommand "yocto-fixture.ext4" { } "truncate -s 2M $out";
            givc.enable = true;
            applications = [
              {
                name = "yocto-chime";
                desktopName = "Yocto Chime";
                exec = "/usr/bin/yocto-chime";
                icon = "audio-volume-high";
              }
            ];
          };
        }
      ];
    }).config;
  gui = host.microvm.vms.gui-vm.evaluatedConfig.config;
  admin = host.microvm.vms.admin-vm.evaluatedConfig.config;
  desktop = lib.findFirst (
    p: p.name or null == "ghaf-desktop-entries"
  ) null gui.environment.systemPackages;
  runner = host.microvm.vms.yocto-vm.evaluatedConfig.config.microvm.declaredRunner;
  closure = pkgs.closureInfo { rootPaths = [ runner ]; };
  waypipe = gui.systemd.user.services.waypipe-yocto-vm;
  audio = gui.systemd.user.sockets.yocto-audio;
in
assert lib.any (
  r: r.from == [ "gui-vm" ] && r.to == [ "yocto-vm" ] && r.permittedRequests == [ "StartApplication" ]
) admin.givc.admin.accessControl.adminRules;
assert lib.hasInfix ''--secctx "yocto"'' waypipe.serviceConfig.ExecStart;
assert lib.hasInfix "--vsock -s 1354" waypipe.serviceConfig.ExecStart;
assert lib.hasSuffix " 1354 3 1354 254"
  host.systemd.services.vsockproxy-yocto-vm.serviceConfig.ExecStart;
assert lib.hasSuffix " 2454 3 2454 254"
  host.systemd.services.vsockproxy-yocto-audio.serviceConfig.ExecStart;
assert audio.socketConfig.ListenStream == "vsock::2454";
pkgs.runCommand "yocto-graphics-test"
  {
    nativeBuildInputs = [
      pkgs.e2fsprogs
      pkgs.jq
      pkgs.patchelf
    ];
  }
  ''
    desktop=${desktop}/share/applications/yocto-chime.desktop
    grep -E '^Exec=.*givc-cli .* start app --vm yocto-vm yocto-chime$' "$desktop"
    grep -Fx 'X-Ghaf-VM=yocto' "$desktop"
    grep -F -- '--vsock 254' ${runner}/bin/microvm-run
    if grep -E -- '--(gpu|vfio|shared-dir)' ${runner}/bin/microvm-run; then exit 1; fi

    disk=$(grep -- '-yocto-givc-config.ext4$' ${closure}/store-paths)
    debugfs -R 'cat config.json' "$disk" | jq -e '
      .capabilities.applications == [{name: "yocto-chime", command: "/usr/bin/ghaf-run-waypipe 1354 /usr/bin/yocto-chime"}]'
    debugfs -R 'cat alsa.conf' "$disk" | grep -F 'VSOCK-CONNECT:2:2454'
    debugfs -R 'dump waypipe waypipe' "$disk"
    test "$(patchelf --print-interpreter waypipe)" = /lib/ld-linux-aarch64.so.1
    test -z "$(patchelf --print-rpath waypipe)"
    touch "$out"
  ''
