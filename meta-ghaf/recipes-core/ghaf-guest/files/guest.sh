#!/bin/sh
# SPDX-FileCopyrightText: 2022-2026 TII (SSRC) and the Ghaf contributors
# SPDX-License-Identifier: Apache-2.0
set -eu

exec 3</dev/ttyS1
test "$(cat /sys/block/vda/ro)" = 1
test ! -e /nix/store
grep ' / ext4 ro,' /proc/mounts
grep " /data ext4 rw," /proc/mounts
if [ -f /data/boot-id ]; then
  echo "Previous boot $(cat /data/boot-id)"
fi
cat /proc/sys/kernel/random/boot_id >/data/boot-id
echo "Current boot $(cat /data/boot-id)"
cat /etc/issue
echo "Ghaf Yocto guest ready on $(uname -m) with $(cat /proc/1/comm)"

while read -r request target <&3; do
  if [ "$request" = network ]; then
    ip -4 addr show
    ip route
    gateway=$(ip route | awk '/^default/ {print $3; exit}')
    case "$target" in
    *[!0-9.]*) continue ;;
    esac
    ping -c 2 -W 2 "${target:-$gateway}" || echo "Network check failed"
  fi
  if [ "$request" = poweroff ]; then
    echo "Ghaf Yocto guest powering off"
    exec systemctl poweroff
  fi
done
