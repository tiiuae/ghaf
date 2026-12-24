#!/run/current-system/sw/bin/bash
# SPDX-FileCopyrightText: 2026 TII (SSRC) and the Ghaf contributors
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail

export ANDROID_HOST_OUT
ANDROID_HOST_OUT=$(dirname "$(dirname "$(realpath "$0")")")
export PATH="$ANDROID_HOST_OUT/bin:/run/current-system/sw/bin"
umask 077
unset ANDROID_RELEASE ANDROID_PREPARE
if [[ ${0##*/} == ghaf-android-prepare ]]; then
  export ANDROID_PREPARE=1
fi
if [[ ${0##*/} == ghaf-android-boot-test || -n ${ANDROID_PREPARE:-} ]]; then
  work=$(mktemp -d "$PWD/cf.XXXXXX")
  trap 'rm -r -- "$work"' EXIT
  export ANDROID_BOOT_TEST=1
else
  work=/persist/storagevm/img/android-vm
fi

# Cuttlefish expands the sparse images in place. Keep userdata, encryption
# metadata and the software KeyMint state together across service restarts.
identity=$(sha256sum "$ANDROID_HOST_OUT/images/vbmeta_system.img")
identity="${identity%% *}-${ANDROID_GIVC_IMAGE:+givc}"
if [[ ! -d $work/images ]]; then
  mkdir -p "$work"
  stage=$(mktemp -d "$work/images.XXXXXX")
  cp --reflink=auto "$ANDROID_HOST_OUT"/images/* "$stage/"
  chmod u+w "$stage"/*.img
  echo "$identity" >"$stage/.identity"
  mv -T "$stage" "$work/images"
elif [[ ! -f $work/images/.identity || $(<"$work/images/.identity") != "$identity" ]]; then
  echo "Android image or management mode changed. Preserve $work and start with a fresh directory." >&2
  exit 1
fi
cd "$work"
export HOME=$PWD ANDROID_PRODUCT_OUT=$PWD/images CUTTLEFISH_INSTANCE=1

if [[ -n ${ANDROID_BOOT_TEST:-} ]]; then
  timeout -k 10 360 unshare -Urnpf --kill-child --mount-proc "$ANDROID_HOST_OUT/bin/ghaf-android-guest"
  if [[ -n ${ANDROID_PREPARE:-} ]]; then
    cd cuttlefish/instances/cvd-1
    tar -cf - -- *composite*.img internal/bootconfig uboot_env.img cuttlefish_config.json
  fi
else
  exec unshare -Urnm "$ANDROID_HOST_OUT/bin/ghaf-android-guest"
fi
