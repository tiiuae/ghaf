# SPDX-FileCopyrightText: 2022-2026 TII (SSRC) and the Ghaf contributors
# SPDX-License-Identifier: Apache-2.0
#
# Ghaf Introduction Website
# Static HTML site explaining Ghaf's architecture and security model
#
{ stdenvNoCC, adwaita-icon-theme }:
stdenvNoCC.mkDerivation {
  pname = "ghaf-intro";
  version = "1.0.0";
  src = ./.;

  dontBuild = true;

  installPhase = ''
    mkdir -p $out
    cp index.html $out/
    cp -r img $out/

    # The device applet's icons, recoloured from Adwaita's dark grey for the dark page
    mkdir -p $out/img/icons
    for icon in status/security-high status/microphone-sensitivity-medium devices/camera-photo \
      devices/network-wireless devices/bluetooth; do
      sed -E 's/fill="#2[de]3[34]3[46]"/fill="#ffffff"/g' \
        ${adwaita-icon-theme}/share/icons/Adwaita/symbolic/$icon-symbolic.svg \
        > $out/img/icons/$(basename $icon)-symbolic.svg
    done
  '';

  meta = {
    description = "Ghaf introduction website - explains architecture and security model";
    platforms = [
      "aarch64-linux"
      "x86_64-linux"
    ];
  };
}
