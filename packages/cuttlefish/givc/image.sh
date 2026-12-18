#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 TII (SSRC) and the Ghaf contributors
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail

images=$1
key=$2
agent=$3
src=$(dirname "$0")
simg2img "$images/super.img" super.raw
lpunpack -p system_ext_a -p system_a -p product_a super.raw .
fsck.erofs --extract=plat_contexts --path=/system/etc/selinux/plat_file_contexts system_a.img
fsck.erofs --extract=ext --preserve system_ext_a.img
install -m755 "$agent" ext/bin/ghaf-givc
install -m644 "$src/android.rc" ext/etc/init/ghaf-givc.rc
policy=ext/etc/selinux
cat "$src/android.cil" >>"$policy/system_ext_sepolicy.cil"
cat >>"$policy/system_ext_file_contexts" <<'LABELS'

/system_ext/bin/ghaf-givc u:object_r:ghaf_givc_exec:s0
/dev/block/vdd u:object_r:ghaf_givc_device:s0
LABELS
# A different digest tells Android init to compile the updated split policy.
cat "$policy/system_ext_sepolicy.cil" "$policy/mapping/202604.cil" |
  sha256sum | cut -d' ' -f1 >"$policy/system_ext_sepolicy_and_mapping.sha256"
cat plat_contexts "$policy/system_ext_file_contexts" >contexts
mkfs.erofs -d0 -zlz4hc,12 -T1230768000 -Uclear --mount-point=/system_ext --file-contexts=contexts new.img ext

# Keep the signed build properties and the original logical partition layout.
props=()
while IFS= read -r prop; do props+=(--prop "$prop"); done < <(
  avbtool info_image --image system_ext_a.img | sed -n "s/^    Prop: \([^ ]*\) -> '\(.*\)'$/\1:\2/p"
)
avbtool add_hashtree_footer --image new.img --partition_name system_ext \
  --partition_size "$(stat -c%s system_ext_a.img)" --hash_algorithm sha256 \
  --salt "$(sha256sum new.img | cut -d' ' -f1)" --do_not_generate_fec "${props[@]}"
rollback=$(avbtool info_image --image "$images/vbmeta_system.img" | awk '/^Rollback Index:/ {print $3}')
avbtool make_vbmeta_image --output "$images/vbmeta_system.img" --padding_size 4096 \
  --algorithm SHA256_RSA4096 --key "$key" --rollback_index "$rollback" \
  --include_descriptors_from_image product_a.img --include_descriptors_from_image system_a.img \
  --include_descriptors_from_image new.img
sector=$(lpdump super.raw | awk '/Name: system_ext_a$/ {ext=1} ext && /linear super/ {print $6; ext=0}')
[[ $sector =~ ^[1-9][0-9]*$ ]]
dd if=new.img of=super.raw bs=1M seek="$((sector * 512))" oflag=seek_bytes conv=notrunc status=none
img2simg -s super.raw "$images/super.img"
