# SPDX-FileCopyrightText: 2026 TII (SSRC) and the Ghaf contributors
# SPDX-License-Identifier: Apache-2.0
{
  runCommand,
  android-tools,
  openssl,
  erofs-utils,
  base,
  image,
  publicKey,
}:
runCommand "cuttlefish-${base.arch}-release"
  {
    nativeBuildInputs = [
      android-tools
      openssl
      erofs-utils
    ];
    passthru = {
      supportsNotifySocket = true;
      registerWithMachined = false;
    };
  }
  ''
    mkdir -p "$out/bin/${base.triple}" "$out/etc" "$out/images"
    install -m444 ${publicKey} "$out/etc/release.pem"
    grep -qx -- '-----BEGIN PUBLIC KEY-----' "$out/etc/release.pem"
    avbtool extract_public_key --key "$out/etc/release.pem" --output release.avbpubkey
    if cmp -s release.avbpubkey ${base}/etc/cvd_rsa4096.avbpubkey; then
      echo "Release key must differ from the Cuttlefish test key" >&2
      exit 1
    fi

    cp ${image}/{*.img,bootloader.crosvm,cuttlefish_config.json,SHA256SUMS,SHA256SUMS.sig} "$out/images/"
    if test -e ${image}/userdata.id; then cp ${image}/userdata.id "$out/images/"; fi
    install -m444 ${./verify.sh} "$out/bin/ghaf-android-verify"
    bash "$out/bin/ghaf-android-verify" "$out/images" "$out/etc/release.pem"
    ln -s "$out/images/"*.img .
    simg2img super.img super.raw
    lpunpack super.raw .
    for file in *_a.img; do mv "$file" "''${file%_a.img}.img"; done
    for part in vbmeta persistent_vbmeta vbmeta_system vbmeta_system_dlkm vbmeta_vendor_dlkm boot init_boot bootconfig uboot_env; do
      avbtool info_image --image "$part.img" >info
      grep -Eq '^Flags: +0$' info
      grep -Eq '^Algorithm: +SHA256_RSA4096$' info
    done
    for part in vbmeta persistent_vbmeta; do
      avbtool verify_image --key "$out/etc/release.pem" --image "$part.img" --follow_chain_partitions
    done
    fsck.erofs --extract=properties --path=/system/build.prop system.img
    if ! grep -Fxq 'ro.product.cpu.abi=${base.abi}' properties; then
      echo "Android image does not match the required ABI ${base.abi}" >&2
      exit 1
    fi
    grep -qx ro.debuggable=0 properties
    grep -qx ro.secure=1 properties
    grep -qx ro.adb.secure=1 properties
    grep -qx dalvik.vm.jdwp-provider=none properties
    if fsck.erofs --path=/etc/init/set_adb.rc --extract=adb-init system_ext.img; then
      echo "Release cannot enable ADB at boot" >&2
      exit 1
    fi
    for path in /system/apex/com.android.adbd.apex /system/xbin/su /adb_keys; do
      if fsck.erofs --path="$path" --extract=forbidden system.img; then
        echo "Forbidden Android release component: $path" >&2
        exit 1
      fi
    done

    cp -r ${base}/{lib,lib64} "$out/"
    cp ${base}/bin/{crosvm,secure_env,sensors_simulator,vhost_device_vsock,socket_vsock_proxy,simg2img,openssl,socat,ghaf-android-{backend,ctl,guest}} "$out/bin/"
    cp ${base}/bin/${base.triple}/crosvm "$out/bin/${base.triple}/"
    install -m755 ${./run.sh} "$out/bin/microvm-run"
  ''
