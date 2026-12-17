# SPDX-FileCopyrightText: 2022-2026 TII (SSRC) and the Ghaf contributors
# SPDX-License-Identifier: Apache-2.0
#
{ inputs, ... }:
{
  # keep-sorted start skip_lines=1 block=yes
  flake.overlays.own-pkgs-overlay = final: _prev: {
    audit-rules = final.callPackage ./pkgs-by-name/audit-rules/package.nix { };
    chrome-extensions = final.callPackage ./chrome-extensions { };
    dendrite-pinecone = final.callPackage ./pkgs-by-name/dendrite-pinecone/package.nix { };
    falcon-launcher = final.callPackage ./falcon-launcher/package.nix { };
    fingwit = final.callPackage ./pkgs-by-name/fingwit/package.nix { };
    flash-script = final.callPackage ./pkgs-by-name/flash-script/package.nix { };
    fleet-desktop = final.callPackage ./pkgs-by-name/fleet-desktop/package.nix { };
    fleet-orbit = final.callPackage ./pkgs-by-name/fleet-orbit/package.nix { };
    gala = final.callPackage ./pkgs-by-name/gala/package.nix { };
    ghaf-build-helper = final.callPackage ./pkgs-by-name/ghaf-build-helper/package.nix { };
    ghaf-cosmic-theme = final.callPackage ./pkgs-by-name/ghaf-cosmic-theme/package.nix { };
    ghaf-cosmic-theme-v1 = final.callPackage ./pkgs-by-name/ghaf-cosmic-theme-v1/package.nix { };
    ghaf-fetch-update = final.callPackage ./pkgs-by-name/ghaf-fetch-update/package.nix { };
    ghaf-initialize-verity-lvm =
      final.callPackage ./pkgs-by-name/ghaf-initialize-verity-lvm/package.nix
        { };
    ghaf-installer = final.callPackage ./pkgs-by-name/ghaf-installer/package.nix { };
    ghaf-intro = final.callPackage ./pkgs-by-name/ghaf-intro/package.nix { };
    ghaf-journal-remote = final.callPackage ./pkgs-by-name/ghaf-journal-remote/package.nix { };
    ghaf-open = final.callPackage ./pkgs-by-name/ghaf-open/package.nix { };
    ghaf-powercontrol = final.callPackage ./ghaf-powercontrol/package.nix { };
    ghaf-prepare-x86-verity-disk =
      final.callPackage ./pkgs-by-name/ghaf-prepare-x86-verity-disk/package.nix
        { };
    ghaf-secure-ab-config = final.callPackage ./pkgs-by-name/ghaf-secure-ab-config/package.nix { };
    ghaf-update-manifest = final.callPackage ./pkgs-by-name/ghaf-update-manifest/package.nix {
      inherit inputs;
    };
    ghaf-vms = final.callPackage ./pkgs-by-name/ghaf-vms/package.nix { };
    gpu-vm-partition-manager-sdk = inputs.gpu-partition-manager.lib.mkSdk { pkgs = final; };
    hardware-scan = final.callPackage ./pkgs-by-name/hardware-scan/package.nix { };
    inherit (inputs.ghaf-runtime-appvm.lib.mkPackages { pkgs = final; })
      ghaf-app-catalog
      ghaf-runtime-appvm
      ghaf-runtime-slot
      ghaf-runtime-store
      ghaf-runtime-transport
      ;
    logseald = inputs.logseald.lib.mkPackage { pkgs = final; };
    make-checks = final.callPackage ./pkgs-by-name/make-checks/package.nix { };
    memsocket = final.callPackage ./pkgs-by-name/memsocket/package.nix { };
    pci-binder = final.callPackage ./pkgs-by-name/pci-binder/package.nix { };
    rtl8126 = final.callPackage ./pkgs-by-name/rtl8126/package.nix { };
    update-docs-depends = final.callPackage ./pkgs-by-name/update-docs-depends/package.nix { };
    user-provision = final.callPackage ./pkgs-by-name/user-provision/package.nix { };
    wait-for-unit = final.callPackage ./pkgs-by-name/wait-for-unit/package.nix { };
    windows-launcher = final.callPackage ./pkgs-by-name/windows-launcher/package.nix { };
  };
  # keep-sorted end
}
