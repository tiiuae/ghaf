# SPDX-FileCopyrightText: 2026 TII (SSRC) and the Ghaf contributors
# SPDX-License-Identifier: Apache-2.0
{
  self,
  lib,
  runCommand,
}:
let
  inherit (self) nixosConfigurations;
  intel = nixosConfigurations.intel-laptop-debug;
  laptop = intel.config;
  withUpdates =
    (intel.extendModules {
      modules = [
        { ghaf.virtualization.microvm.runtimeAppvm.catalogUrl = "https://example.org/catalog.json"; }
      ];
    }).config;
  usesOnlineCatalog =
    host:
    (builtins.fromJSON host.environment.etc."ghaf/runtime-appvm/config.json".text).useOnlineCatalog;
  withoutRuntime =
    (intel.extendModules {
      modules = [ { ghaf.virtualization.microvm.runtimeAppvm.enable = false; } ];
    }).config;
  orin = nixosConfigurations.nvidia-jetson-orin-agx-verity-debug-from-x86_64.config;
  slots = map (i: "rtapp-${toString i}-vm") (lib.range 1 8);
  checkSlots =
    host: system: playback:
    let
      admin = host.microvm.vms.admin-vm.evaluatedConfig.config;
      journal = admin.ghaf.logging.journalServer;
      receiver = admin.systemd.services.ghaf-journal-receiver;
      gui = host.microvm.vms.gui-vm.evaluatedConfig.config;
      borders = lib.listToAttrs (
        map (
          rule: lib.nameValuePair rule.identifier rule.color
        ) gui.ghaf.graphics.cosmic.securityContext.rules
      );
      slotColors = map (slot: borders.${lib.removeSuffix "-vm" slot}) slots;
      catalog = builtins.fromJSON (
        builtins.readFile host.environment.etc."ghaf/runtime-appvm/catalog.json".source
      );
      checkSlot =
        name:
        let
          vm = host.microvm.vms.${name};
          guest = vm.evaluatedConfig.config;
          manager = "ghaf-mem-manager-${name}";
          services = host.systemd.services;
        in
        !vm.autostart
        && builtins.elem "network-online.target" guest.systemd.services.ghaf-runtime-install.wants
        && builtins.elem "network-online.target" guest.systemd.services.ghaf-runtime-install.after
        && guest.microvm.vcpu == 2
        && guest.microvm.hypervisor == "crosvm"
        && !guest.microvm.storeOnDisk
        && builtins.elem "--pmem-ext2" guest.microvm.crosvm.extraArgs
        && guest.fileSystems."/nix/.ro-store".device == "/dev/pmem0"
        && builtins.elem "ro" guest.fileSystems."/nix/.ro-store".options
        && guest.microvm.balloon
        && guest.microvm.mem == 1536
        && builtins.elem "microvm@${name}.service" services.${manager}.wantedBy
        && !(builtins.elem "${manager}.service" services.balloon-manager.requires)
        && builtins.hasAttr "ghaf/runtime-appvm/bases/${name}" host.environment.etc
        && guest.microvm.writableStoreOverlay == "/nix/.rw-store"
        &&
          guest.fileSystems."/nix/store".overlay.lowerdir == [
            "/nix/.ro-store"
            "/nix/.rw-store/app-lower"
          ]
        && guest.ghaf.services.audio.enable == playback
        && guest.ghaf.logging.journalClient.enable
        && journal.tls.pinnedCertificates.${name} == "/run/ghaf-runtime-trust/${name}/leaf.der"
        && (playback -> guest.environment.variables.PULSE_SERVER == "tcp:audio-vm:4714")
        && !(guest.systemd.sockets ? ghaf-runtime-pulse);
    in
    lib.all checkSlot slots
    && lib.allUnique slotColors
    && journal.enable
    && journal.tls.caFile == "/run/ghaf-runtime-ca.pem"
    && builtins.elem "ca:${journal.tls.caFile}" receiver.serviceConfig.LoadCredential
    && builtins.elem "ghaf-runtime-ca.service" receiver.requires
    && builtins.elem "ghaf-runtime-ca.service" receiver.after
    && !(host.systemd.sockets ? ghaf-runtime-pulse)
    && !(usesOnlineCatalog host)
    && !(host.systemd.timers ? ghaf-runtime-catalog)
    && lib.all (id: builtins.elem id (map (app: app.id) catalog.apps)) [
      "galculator"
      "mousepad"
      "firefox"
    ]
    && lib.all (app: app.system == system) catalog.apps;
  sameIdentity =
    name:
    let
      identity = host: lib.getAttrs [ "ipv4" "cid" ] host.ghaf.networking.hosts.${name};
    in
    identity withoutRuntime == identity laptop;
in
assert lib.assertMsg (
  usesOnlineCatalog withUpdates && withUpdates.systemd.timers ? ghaf-runtime-catalog
) "Opting into HTTPS catalog updates must enable both download and use";
assert lib.assertMsg (checkSlots laptop "x86_64-linux"
  true
) "Invalid Intel laptop runtime AppVM configuration";
assert lib.assertMsg (checkSlots orin "aarch64-linux"
  false
) "Invalid Orin runtime AppVM configuration";
assert lib.assertMsg (lib.any
  (
    rule:
    (rule.description or "") == "USB mass storage"
    && lib.all (name: builtins.elem name rule.allowedVms) slots
  )
  laptop.ghaf.hardware.passthrough.vhotplug.prependUsbRules
) "Runtime slots must support explicit USB storage assignment";
assert lib.assertMsg (lib.all sameIdentity (
  builtins.attrNames withoutRuntime.microvm.vms
)) "Enabling runtime AppVMs must preserve existing VM identities";
runCommand "runtime-appvm-platforms" { } "touch $out"
