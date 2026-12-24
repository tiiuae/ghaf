# SPDX-FileCopyrightText: 2022-2026 TII (SSRC) and the Ghaf contributors
# SPDX-License-Identifier: Apache-2.0
{
  self,
  inputs,
  ...
}:
{
  imports = [
    inputs.pkgs-by-name-for-flake-parts.flakeModule
    ./own-pkgs-overlay.nix
  ];
  perSystem =
    {
      pkgs,
      lib,
      ...
    }:
    let
      inherit (pkgs) callPackage;
      cuttlefish =
        isX86:
        callPackage ./cuttlefish {
          inherit isX86;
          inherit (inputs.givc.packages.${pkgs.stdenv.buildPlatform.system}) givc-agent;
        };
      androidSigner =
        name: base:
        pkgs.writeShellApplication {
          inherit name;
          runtimeInputs = with pkgs; [
            android-tools
            coreutils
            cpio
            diffutils
            e2fsprogs
            unzip
            (erofs-utils.override { selinuxSupport = true; })
            fakeroot
            findutils
            gawk
            gnugrep
            gnused
            lz4
            openssl
            python3
          ];
          text = ''
            exec fakeroot -- bash ${./cuttlefish/release}/sign.sh ${base} "$@"
          '';
        };
    in
    {
      #use the pkgs-by-name-for-flake-parts to get the packages
      # exposed to downstream projects
      pkgsDirectory = ./pkgs-by-name;

      packages.cuttlefish-arm64 = cuttlefish false;
      packages.cuttlefish-x86_64 = cuttlefish true;
      packages.ghaf-android-sign = androidSigner "ghaf-android-sign" (cuttlefish false);
      packages.ghaf-android-sign-x86_64 = androidSigner "ghaf-android-sign-x86_64" (cuttlefish true);

      packages.logseald = inputs.logseald.lib.mkPackage { inherit pkgs; };

      apps.ghaf-ota-update = {
        type = "app";
        program = "${(pkgs.extend self.overlays.default).ota-update}/bin/ota-update";
      };

      # Generate comprehensive documentation with enhanced module coverage
      packages.doc =
        let
          cfg = lib.nixosSystem {
            # Enhanced from intel-laptop-debug with broader module coverage
            specialArgs = {
              inherit inputs;
            };
            modules = [
              # Original proven working base
              self.nixosModules.reference-profiles
              self.nixosModules.disko-debug-partition
              self.nixosModules.hardware-intel-laptop
              self.nixosModules.profiles-workstation

              # Additional modules for comprehensive options coverage
              self.nixosModules.reference-appvms
              self.nixosModules.development

              {
                nixpkgs = {
                  hostPlatform.system = "x86_64-linux";
                  config = {
                    allowUnfree = true;
                    permittedInsecurePackages = [
                      "jitsi-meet-1.0.8792"
                    ];
                  };
                  overlays = [
                    inputs.ghafpkgs.overlays.default
                    inputs.givc.overlays.default
                    self.overlays.default
                  ];
                };

                # Enable profiles for broader options documentation
                ghaf = {
                  profiles.debug.enable = true;
                  reference.profiles.mvp-user-trial.enable = true;
                };
              }
            ];
          };
        in
        callPackage ../docs {
          revision = lib.strings.fileContents ../.version;
          inherit (cfg) options;
          inherit (cfg.pkgs) givc-docs;
        };
    };
}
