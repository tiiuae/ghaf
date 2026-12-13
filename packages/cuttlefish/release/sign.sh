#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 TII (SSRC) and the Ghaf contributors
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail

# Run outside Nix. The signing key never becomes a derivation input.
if (($# != 4)) && ! [[ $# == 6 && $5 == --compatible-with ]]; then
  echo "Usage: ghaf-android-sign[-x86_64] KEY.pem PREPARED-DIRECTORY OUTPUT-DIRECTORY [--compatible-with PREVIOUS-SIGNED-DIRECTORY]" >&2
  echo "Use --compatible-with only for bidirectionally compatible userdata and KeyMint state." >&2
  exit 1
fi
export LC_ALL=C
umask 077
base=$(realpath "$1")
key=$(realpath "$2")
layout=$(realpath "$3")
dest=$(realpath -m "$4")
src=$(dirname "$(realpath "$0")")
previous=
if (($# == 6)); then previous=$(realpath "$6"); fi
mkdir "$dest"
work=$(mktemp -d)
trap 'rm -r -- "$work"' EXIT
cd "$work"
if [[ -n $previous ]]; then
  openssl pkey -in "$key" -pubout -out public.pem
  identity=$(bash "$src/verify.sh" "$previous" public.pem) || {
    echo "Cannot verify the previous Android release" >&2
    exit 1
  }
fi
avbtool extract_public_key --key "$key" --output public.avbpubkey
if cmp -s public.avbpubkey "$base/etc/cvd_rsa4096.avbpubkey"; then
  echo "Refusing the public Cuttlefish test key" >&2
  exit 1
fi
test "$(stat -c%s public.avbpubkey)" = 1032
simg2img "$base/images/super.img" super.raw
lpunpack super.raw .
for file in *_a.img; do mv "$file" "${file%_a.img}.img"; done
for part in system product vendor system_ext; do
  fsck.erofs --extract="$part" --preserve "$part.img"
done

# Remove the init entry points, including the guest-side vsock-to-ADB relay.
hw=system/system/etc/init/hw
sed -i '/^service adbd /,/^$/d' "$hw/init.usb.rc"
sed -i '/^service console /,/^$/d' "$hw/init.rc"
sed -i '/^service socket_vsock_proxy /,/^$/d' vendor/etc/init/init.cutf_cvm.rc
sed -i '/^    start socket_vsock_proxy$/d' vendor/etc/init/init.cutf_cvm.rc
# SystemServer links these libraries even when no debug daemon is installed.
unzip -p system/system/apex/com.android.adbd.apex apex_payload.img >adb.img
for lib in libadb_pairing_{auth,connection,server}.so; do
  debugfs -R "dump /lib64/$lib $lib" adb.img
  install -m644 "$lib" "system/system/lib64/$lib"
done
rm system/adb_keys system/system/xbin/su system/system/apex/com.android.adbd.apex
rm system_ext/etc/init/set_adb.rc system_ext/bin/set_adb.sh
sed -i '/^on property:sys.boot_completed=/s/$/ \&\& property:ro.debuggable=0 \&\& property:ro.secure=1 \&\& property:ro.adb.secure=1 \&\& property:ro.boot.verifiedbootstate=green/' system_ext/etc/init/ghaf-givc.rc
# Permit only the signed vbmeta chain, with no alternate GSI trust anchors.
sed -i 's|,avb_keys=/avb||g' vendor/etc/fstab.cf.*
sed -i -e 's/^ro.debuggable=1$/ro.debuggable=0/' -e 's/^persist.sys.usb.config=adb$/persist.sys.usb.config=none/' system/system/build.prop
echo 'ro.adb.secure=1' >>system/system/build.prop
echo 'dalvik.vm.jdwp-provider=none' >>system/system/build.prop
sed -i 's/^persist.adb.tcp.port=5555$/persist.adb.tcp.port=-1/' product/etc/build.prop
grep -qx 'ro.debuggable=0' system/system/build.prop
grep -qx 'ro.secure=1' system/system/build.prop
grep -qx 'persist.adb.tcp.port=-1' product/etc/build.prop

props() {
  args=()
  while IFS= read -r prop; do args+=(--prop "$prop"); done < <(
    avbtool info_image --image "$1" | sed -n "s/^    Prop: \([^ ]*\) -> '\(.*\)'$/\1:\2/p"
  )
}
for part in system product vendor system_ext; do
  prefix=/
  cp system/system/etc/selinux/plat_file_contexts contexts
  if [[ $part != system ]]; then
    prefix="/$part"
    cat "$part/etc/selinux/${part}_file_contexts" >>contexts
  fi
  mkfs.erofs -d0 -zlz4hc,12 -T1230768000 -Uclear --mount-point="$prefix" --file-contexts=contexts new.img "$part"
  props "$part.img"
  avbtool add_hashtree_footer --image new.img --partition_name "$part" \
    --partition_size "$(stat -c%s "$part.img")" --hash_algorithm sha256 \
    --do_not_generate_fec "${args[@]}"
  mv new.img "$part.img"
  sector=$(lpdump super.raw | awk -v part="${part}_a" '$1=="Name:" {matched=($2==part)} matched && /linear super/ {print $6}')
  [[ $sector =~ ^[0-9]+$ ]]
  dd if="$part.img" of=super.raw bs=1M seek="$((sector * 512))" oflag=seek_bytes conv=notrunc status=none
done
img2simg -s super.raw "$dest/super.img"
cp "$base/images/"{boot,init_boot,pvmfw,userdata}.img "$dest/"
unpack_bootimg --boot_img "$base/images/vendor_boot.img" --out vendor-boot --format=mkbootimg -0 >mkboot.args
mkdir ramdisk
(
  cd ramdisk
  lz4 -dc ../vendor-boot/vendor_ramdisk00 | cpio --quiet -id
  sed -i 's|,avb_keys=/avb||g' first_stage_ramdisk/system/etc/fstab.cf.*
  find . -print0 | LC_ALL=C sort -z | cpio --quiet --null -o -H newc | lz4 -l -12 -c >../vendor-boot/vendor_ramdisk00
)
mapfile -d '' -t mkboot <mkboot.args
mkbootimg "${mkboot[@]}" --vendor_boot "$dest/vendor_boot.img"
props "$base/images/vendor_boot.img"
avbtool add_hash_footer --image "$dest/vendor_boot.img" --partition_name vendor_boot \
  --partition_size "$(stat -c%s "$base/images/vendor_boot.img")" "${args[@]}"
cp "$layout/uboot_env.img" "$dest/"
cp "$layout/internal/bootconfig" "$dest/bootconfig.img"
chmod u+w "$dest"/*.img
rollback=$(avbtool info_image --image "$base/images/vbmeta.img" | awk '/^Rollback Index:/ {print $3}')
sign=(--algorithm SHA256_RSA4096 --key "$key")
for part in boot init_boot uboot_env bootconfig; do
  image="$dest/$part.img"
  size=$(stat -c%s "$image")
  props "$image"
  avbtool erase_footer --image "$image"
  avbtool add_hash_footer --image "$image" --partition_name "$part" --partition_size "$size" \
    --rollback_index "$rollback" "${sign[@]}" "${args[@]}"
done
vbmeta() {
  local name=$1
  shift
  avbtool make_vbmeta_image --output "$dest/$name.img" --padding_size 65536 \
    --rollback_index "$rollback" "${sign[@]}" "$@"
}
vbmeta vbmeta_system --include_descriptors_from_image product.img \
  --include_descriptors_from_image system.img --include_descriptors_from_image system_ext.img
for part in system_dlkm vendor_dlkm; do
  vbmeta "vbmeta_$part" --include_descriptors_from_image "$part.img"
done
vbmeta vbmeta --chain_partition boot:2:public.avbpubkey --chain_partition init_boot:3:public.avbpubkey \
  --chain_partition vbmeta_system:1:public.avbpubkey --chain_partition vbmeta_system_dlkm:5:public.avbpubkey \
  --chain_partition vbmeta_vendor_dlkm:4:public.avbpubkey --include_descriptors_from_image "$dest/pvmfw.img" \
  --include_descriptors_from_image "$dest/vendor_boot.img" --include_descriptors_from_image vendor.img \
  --include_descriptors_from_image odm.img --include_descriptors_from_image odm_dlkm.img
vbmeta persistent_vbmeta --chain_partition bootconfig:2:public.avbpubkey --chain_partition uboot_env:1:public.avbpubkey
python3 "$src/layout.py" "$base" "$layout" "$dest"
cd "$dest"
files=(*.img bootloader.crosvm cuttlefish_config.json)
if [[ -n $previous ]]; then
  for disk in os_composite.img persistent_composite.img; do
    cmp "$previous/$disk" "$disk"
  done
  echo "${identity%% *}" >userdata.id
  files+=(userdata.id)
fi
sha256sum -- "${files[@]}" >SHA256SUMS
openssl dgst -sha256 -sign "$key" -out SHA256SUMS.sig SHA256SUMS
