#!/run/current-system/sw/bin/bash
# SPDX-FileCopyrightText: 2026 TII (SSRC) and the Ghaf contributors
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail

export ANDROID_HOST_OUT
ANDROID_HOST_OUT=$(dirname "$(dirname "$(realpath "$0")")")
export PATH="$ANDROID_HOST_OUT/bin:/run/current-system/sw/bin" LC_ALL=C OPENSSL_CONF=/dev/null
export ANDROID_RELEASE=1 CUTTLEFISH_INSTANCE=1
unset ANDROID_GUI_CID ANDROID_GUI_PORT ANDROID_BOOT_TEST ANDROID_PREPARE
umask 077
cd "$ANDROID_HOST_OUT/images"
identity=$(bash ../bin/ghaf-android-verify . ../etc/release.pem)
if [[ ${1:-} == --verify ]]; then exit 0; fi
: "${ANDROID_GIVC_IMAGE:?release requires authenticated GIVC}"
work=/persist/storagevm/img/android-vm
if [[ ! -e $work ]]; then
  stage=$(mktemp -d "$work.XXXXXX")
  trap 'rm -r -- "$stage"' EXIT
  simg2img userdata.img "$stage/userdata.img"
  truncate -s 64M "$stage/metadata.img"
  truncate -s 1M "$stage/factory_reset_protected.img"
  truncate -s 2G "$stage/sdcard.img"
  truncate -s 2M "$stage"/{pstore,access-kregistry,hwcomposer-pmem}
  mkdir "$stage/internal"
  echo "$identity" >"$stage/.release"
  mv -T "$stage" "$work"
  trap - EXIT
fi
cd "$work"
if [[ ! -f .release || $(<.release) != "$identity" ]]; then
  echo "Android release is incompatible with existing private data" >&2
  exit 1
fi
export HOME=$PWD
exec unshare -Urnm "$ANDROID_HOST_OUT/bin/ghaf-android-guest"
