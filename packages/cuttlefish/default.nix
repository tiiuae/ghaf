# SPDX-FileCopyrightText: 2026 TII (SSRC) and the Ghaf contributors
# SPDX-License-Identifier: Apache-2.0
{
  runCommand,
  patchelf,
  pkgs,
  pkgsCross,
  python3,
  isX86 ? false,
  cacert,
  curl,
  jq,
  unzip,
  zip,
  android-tools,
  erofs-utils,
  fakeroot,
  givc-agent,
  go_1_26,
  openssl,
}:
let
  target =
    if !isX86 then
      pkgsCross.aarch64-multiplatform
    else if pkgs.stdenv.hostPlatform.isx86_64 then
      pkgs
    else
      pkgsCross.gnu64;
  arch = if isX86 then "x86_64" else "arm64";
  machine = if isX86 then "x86_64" else "aarch64";
  abi = if isX86 then "x86_64" else "arm64-v8a";
  triple = if isX86 then "x86_64-linux-gnu" else "aarch64-linux-musl";
  management = runCommand "android-givc" { nativeBuildInputs = [ go_1_26 ]; } ''
    export CGO_ENABLED=0 GOCACHE="$TMPDIR/cache" HOME="$TMPDIR" GOFLAGS="-mod=vendor -trimpath"
    mkdir source
    cd source
    ln -s ${givc-agent.src}/{modules,go.mod,go.sum} .
    ln -s ${givc-agent.goModules} vendor
    ln -s ${./givc} android
    go test -ldflags="-linkmode internal" ./android
    export GOARCH=${if isX86 then "amd64" else "arm64"} GOOS=linux
    go build -ldflags="-s -w -linkmode internal" -o "$out/bin/ghaf-givc" ./android
    go build -ldflags="-s -w -linkmode internal" -o "$out/bin/ghaf-android-ctl" ./android/control
  '';
  build = "17174557";
  product = "aosp_cf_${arch}_only_phone";
  fetchArtifact =
    name: hash:
    runCommand name
      {
        nativeBuildInputs = [
          curl
          jq
        ];
        SSL_CERT_FILE = "${cacert}/etc/ssl/certs/ca-bundle.crt";
        outputHash = hash;
        outputHashMode = "flat";
      }
      ''
        # Android CI issues a short-lived signed URL on each artifact page.
        url=$(curl -fsSL --retry 3 'https://ci.android.com/builds/submitted/${build}/${product}-userdebug/latest/${name}' |
          sed -n 's/^  var JSVariables = \(.*\);$/\1/p' | jq -er .artifactUrl)
        curl -fsSL --retry 3 "$url" -o "$out"
      '';
  host = fetchArtifact "cvd-host_package.tar.gz" (
    if isX86 then
      "sha256-2OXfpWP/g45KtCJA953SDTuzpnQL6bPo3e1W+RrKTVE="
    else
      "sha256-ntTQlo6HEDANKu88ez1zIoUopRfhOVbECCrnf3Mrmxs="
  );
  images = fetchArtifact "${product}-img-${build}.zip" (
    if isX86 then
      "sha256-CPsBBh2HdBM24Cfh5Gz7PFJEpIS2LgeqBVBoeTeSPXQ="
    else
      "sha256-LigzVCOrsCC7pHqMLzg25ZFR590OVqcntYxGgPDhxTg="
  );
in
runCommand "cuttlefish-${arch}-${build}"
  {
    passthru = {
      inherit
        arch
        triple
        machine
        abi
        ;
      supportsNotifySocket = true;
      registerWithMachined = false;
    };
    nativeBuildInputs = [
      android-tools
      (erofs-utils.override { selinuxSupport = true; })
      fakeroot
      openssl
      patchelf
      unzip
    ];
  }
  ''
    mkdir -p "$out/images"
    tar xzf ${host} ./lib64 ./bin/{assemble_cvd,adb,secure_env,sensors_simulator,vhost_device_vsock,socket_vsock_proxy} \
      ./bin/{crosvm,${triple}/crosvm,avbtool,extract-ikconfig,unpack_bootimg,mkenvimage_slim,newfs_msdos,simg2img,lz4} \
      ./etc/{bootloader_${machine}/bootloader.crosvm,cvd_config/cvd_config_phone.json,cvd_avb_testkey_rsa{2048,4096}.pem,cvd_rsa{2048,4096}.avbpubkey}
    mv bin etc "$out/"
    # Keep only libraries reachable from the selected Cuttlefish tools.
    mkdir "$out/lib64"
    ${pkgs.lib.optionalString isX86 ''
      cp -L ${target.stdenv.cc.cc.lib}/lib/libgcc_s.so.1 "$out/lib64/"
      cp -L ${target.libdrm}/lib/libdrm.so.2 "$out/lib64/"
    ''}
    copyLibs() {
      local lib needed
      needed=$(patchelf --print-needed "$1")
      for lib in $needed; do
        ${pkgs.lib.optionalString isX86 ''
          case "$lib" in
            ld-linux-x86-64.so.2|libc.so.6|libdl.so.2|libm.so.6|libpthread.so.0|librt.so.1|libutil.so.1) continue ;;
          esac
        ''}
        if [[ ! -e "$out/lib64/$lib" ]]; then
          cp "lib64/$lib" "$out/lib64/"
          copyLibs "lib64/$lib"
        fi
      done
    }
    for exe in "$out"/bin/{*,${triple}/crosvm}; do
      if [[ -f $exe && $exe != */bin/crosvm && $exe != */extract-ikconfig ]]; then
        copyLibs "$exe"
        ${pkgs.lib.optionalString isX86 ''
          # Soong appends a Python ZIP to these launchers. Keep it at EOF
          # when patchelf grows the ELF to fit the NixOS loader path.
          case "$exe" in
            */avbtool|*/unpack_bootimg)
              offset=$(${python3}/bin/python3 -c 'import sys, zipfile; print(min(i.header_offset for i in zipfile.ZipFile(sys.argv[1]).infolist()))' "$exe")
              tail -c "+$((offset + 1))" "$exe" >payload.zip
              truncate -s "$offset" "$exe"
              ;;
          esac
          patchelf --set-interpreter /run/current-system/sw/bin/ld.so "$exe"
          if test -e payload.zip; then
            cat payload.zip >>"$exe"
            rm payload.zip
            mv "$exe" launcher.zip
            ${zip}/bin/zip -A launcher.zip
            mv launcher.zip "$exe"
          fi
        ''}
      fi
    done
    unzip -q ${images} -d "$out/images"
    mkdir image-build
    (cd image-build
      chmod u+w "$out/images/"{super,vbmeta_system}.img
      fakeroot -- bash ${./givc}/image.sh "$out/images" "$out/etc/cvd_avb_testkey_rsa4096.pem" ${management}/bin/ghaf-givc
    )
    install -m755 ${management}/bin/ghaf-android-ctl "$out/bin/"
    sed -i '1s|^#!/bin/bash$|#!/bin/sh|' "$out/bin/crosvm"
    ${pkgs.lib.optionalString isX86 ''
      sed -i 's|^export LD_PRELOAD=libdrm.so.2$|export LD_PRELOAD="$(dirname "$0")/../lib64/libdrm.so.2"|' "$out/bin/crosvm"
    ''}
    install -m755 ${target.pkgsStatic.socat}/bin/socat "$out/bin/socat"
    install -m755 ${./run.sh} "$out/bin/microvm-run"
    ln -s microvm-run "$out/bin/ghaf-android-boot-test"
    ln -s microvm-run "$out/bin/ghaf-android-prepare"
    install -m755 ${./guest.sh} "$out/bin/ghaf-android-guest"
    install -m755 ${./shutdown.sh} "$out/bin/microvm-shutdown"

    ${target.stdenv.cc}/bin/${target.stdenv.cc.targetPrefix}cc -Wall -Wextra -Werror -Os \
      ${./backend.c} -o "$out/bin/ghaf-android-backend"
    patchelf --set-interpreter /run/current-system/sw/bin/ld.so --remove-rpath "$out/bin/ghaf-android-backend"

    # Keep the bundle relocatable on Ghaf hosts with a read-only Nix store.
    mkdir "$out/lib"
    cp ${target.openssl.bin}/bin/openssl "$out/bin/"
    cp -L ${target.openssl.out}/lib/{libcrypto,libssl}.so.3 "$out/lib/"
    chmod u+w "$out/lib/"* "$out/bin/openssl"
    patchelf --set-interpreter /run/current-system/sw/bin/ld.so --set-rpath '$ORIGIN/../lib' "$out/bin/openssl"
    for lib in "$out/lib/"*; do
      patchelf --set-rpath '$ORIGIN' "$lib"
    done
  ''
