# SPDX-FileCopyrightText: 2026 TII (SSRC) and the Ghaf contributors
# SPDX-License-Identifier: Apache-2.0
{
  self,
  lib,
  binutils,
  openssl,
  runCommand,
  unzip,
}:
let
  agx = self.nixosConfigurations.nvidia-jetson-orin-agx-debug;
  runner =
    target:
    let
      host = target.extendModules {
        modules = [ { ghaf.virtualization.microvm.android.enable = true; } ];
      };
      vm = host.config.microvm.vms.android-vm.evaluatedConfig.config.microvm;
    in
    assert vm.hypervisor == "crosvm";
    assert lib.elem "microvm@android-vm.service" host.config.systemd.targets.microvms.wants;
    vm.declaredRunner;
  nxRunner = runner self.nixosConfigurations.nvidia-jetson-orin-nx-debug-from-x86_64;
  agxRunner = runner self.nixosConfigurations.nvidia-jetson-orin-agx-debug-from-x86_64;
  intelRunner = runner self.nixosConfigurations.intel-laptop-debug;
  host =
    (agx.extendModules {
      modules = [
        {
          ghaf.virtualization.microvm.android = {
            enable = true;
            mem = 3072;
            vcpu = 2;
          };
        }
      ];
    }).config;
  releaseConfig =
    target: options:
    (target.extendModules {
      modules = [
        {
          ghaf.virtualization.microvm.android = {
            enable = true;
          }
          // options;
        }
      ];
    }).config;
  # Evaluate service wiring without putting a signing key in the test closure.
  signed = {
    releaseImage = ./.;
    releasePublicKey = ./android.nix;
  };
  production = self.nixosConfigurations.nvidia-jetson-orin-agx-release;
  ab = self.nixosConfigurations.nvidia-jetson-orin-agx-verity-luks-debug;
  release = releaseConfig production signed;
  trial = releaseConfig ab signed;
  health = trial.systemd.services.ghaf-boot-health;
  releaseService = release.systemd.services."microvm@android-vm";
  gui = cfg: cfg.microvm.vms.gui-vm.evaluatedConfig.config;
  hasAndroidLauncher =
    cfg:
    lib.any (app: app.name == "ghaf-android" && app.exec != null) (gui cfg).ghaf.graphics.launchers;
  service = host.systemd.services."microvm@android-vm";
in
runCommand "android-guest"
  {
    nativeBuildInputs = [
      openssl
      binutils
      unzip
    ];
  }
  (
    assert nxRunner.outPath == agxRunner.outPath;
    assert nxRunner.outPath == self.packages.x86_64-linux.cuttlefish-arm64.outPath;
    assert intelRunner.outPath == self.packages.x86_64-linux.cuttlefish-x86_64.outPath;
    assert !(agx.config.microvm.vms ? android-vm);
    assert !(hasAndroidLauncher agx.config);
    assert hasAndroidLauncher host;
    assert !(hasAndroidLauncher release);
    assert !(releaseService.environment ? ANDROID_GUI_CID);
    assert !(releaseService.environment ? ANDROID_GUI_PORT);
    assert
      releaseService.environment.ANDROID_ADMIN_CID == toString release.ghaf.networking.hosts.admin-vm.cid;
    assert lib.all
      (
        target:
        !(builtins.tryEval
          (releaseConfig target { })
          .microvm.vms.android-vm.evaluatedConfig.config.microvm.declaredRunner.outPath
        ).success
      )
      [
        production
        ab
      ];
    assert lib.elem "install-microvm-android-vm.service"
      trial.systemd.services."microvm@android-vm".requires;
    assert lib.elem "microvm@android-vm.service" health.after;
    assert lib.elem "microvm@android-vm.service" health.wants;
    assert lib.all (
      name: lib.elem "microvm@${name}.service" health.after
    ) ab.config.ghaf.boot-health.requiredVmNames;
    assert !(lib.elem "system-login.target" trial.systemd.services."microvm@android-vm".after);
    assert service.environment.ANDROID_GUI_CID == toString (gui host).microvm.vsock.cid;
    assert lib.elem "microvm@android-vm.service" host.systemd.targets.microvms.wants;
    assert lib.elem "microvms.target" host.systemd.services.install-microvm-android-vm.wantedBy;
    assert service.serviceConfig.Type == "notify";
    assert service.environment.ANDROID_GIVC_IMAGE == "${host.givc.tls.storagePath}/android-vm.img";
    assert lib.any (a: a.name == "android-vm" && a.protocol == "vsock") host.givc.tls.agents;
    assert lib.elem "microvm@android-vm.service" host.givc.host.capabilities.vmServices.appVms;
    assert lib.any (
      rule:
      rule.from == [ "gui-vm" ]
      && rule.to == [ "android-vm" ]
      &&
        rule.permittedRequests == [
          "StartApplication"
          "GetUnitStatus"
        ]
    ) host.microvm.vms.admin-vm.evaluatedConfig.config.givc.admin.accessControl.adminRules;
    assert service.environment.ANDROID_MEMORY_MB == "3072";
    assert service.environment.ANDROID_CPUS == "2";
    assert !(lib.elem "android-vm" host.ghaf.common.vms);
    assert !(host.systemd.services ? ghaf-crosvm-shutdown-android-vm);
    ''
      check_runner() {
        local runner=$1 machine=$2 binary
        test -x "$runner/bin/ghaf-android-boot-test"
        for binary in "$runner"/bin/{ghaf-android-ctl,ghaf-android-backend,assemble_cvd,*-linux-*/crosvm}; do
          readelf -h "$binary" | grep -E "Machine: +$machine$"
        done
      }
      check_runner ${nxRunner} AArch64
      check_runner ${intelRunner} 'Advanced Micro Devices X86-64'
      for tool in ${intelRunner}/bin/{avbtool,unpack_bootimg}; do
        unzip -tqq "$tool"
      done

      mkdir bin etc images
      export ANDROID_GIVC_IMAGE=test
      openssl genrsa -out private.pem 2048
      openssl pkey -in private.pem -pubout -out etc/release.pem
      cp ${../../packages/cuttlefish/release/verify.sh} bin/ghaf-android-verify
      substitute ${../../packages/cuttlefish/release/run.sh} bin/microvm-run \
        --replace-fail /run/current-system/sw/bin "$PATH" \
        --replace-fail /persist/storagevm/img/android-vm "$PWD/state" \
        --replace-fail 'simg2img userdata.img' 'cp userdata.img' \
        --replace-fail 'exec unshare -Urnm' 'touch'
      sign() (
        cd images
        sha256sum -- *.img bootloader.crosvm cuttlefish_config.json "$@" >SHA256SUMS
        openssl dgst -sha256 -sign ../private.pem -out SHA256SUMS.sig SHA256SUMS
      )
      touch images/{userdata.img,bootloader.crosvm,cuttlefish_config.json}
      echo A >images/boot.img
      sign
      bash bin/microvm-run
      cp -r images original
      echo private >state/userdata.img
      echo B >images/boot.img
      sign
      if bash bin/microvm-run; then exit 1; fi
      cut -d' ' -f1 state/.release >images/userdata.id
      if bash bin/microvm-run; then exit 1; fi
      sign userdata.id
      bash bin/microvm-run
      grep -qx private state/userdata.img
      mv images updated
      mv original images
      bash bin/microvm-run
      grep -qx private state/userdata.img
      touch "$out"
    ''
  )
