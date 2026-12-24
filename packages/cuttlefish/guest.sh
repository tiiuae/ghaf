#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 TII (SSRC) and the Ghaf contributors
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail
ulimit -c 0
# A low soft limit prevents crosvm from creating the virtio eventfds.
ulimit -Sn 8192
mount -t tmpfs tmpfs /tmp
ip link set lo up

cpus=${ANDROID_CPUS:-4}
mem=${ANDROID_MEMORY_MB:-4096}
boot_args=()
disks=()
if [[ -n ${ANDROID_PREPARE:-} ]]; then
  boot_args+=(--extra_bootconfig_args=androidboot.ghaf_givc=1)
elif [[ -n ${ANDROID_GIVC_IMAGE:-} ]]; then
  # The host provisions an ext4 image per agent. Only pass this VM's PEMs,
  # on a read-only disk backed by the runner's private tmpfs.
  for file in ca-cert.pem cert.pem key.pem; do
    "$ANDROID_DEBUGFS" -R "cat /$file" "$ANDROID_GIVC_IMAGE" >"/tmp/$file"
    test -s "/tmp/$file"
  done
  cat /tmp/{ca-cert,cert,key}.pem >/tmp/givc.pem
  test "$(stat -c%s /tmp/givc.pem)" -le 16384
  truncate -s 16384 /tmp/givc.pem
  disks+=("--block=path=/tmp/givc.pem,ro=true")
  boot_args+=(--extra_bootconfig_args=androidboot.ghaf_givc=1)
fi

if [[ -n ${ANDROID_RELEASE:-} ]]; then
  # The signed composite descriptors expose only private data partitions
  # as writable. No overlay can shadow verified boot or system blocks.
  mkdir -p /tmp/android/instances/cvd-1/logs
  ln -s "$PWD/internal" /tmp/android/instances/cvd-1/internal
  ln -s "$ANDROID_HOST_OUT"/images/* /tmp/android/
  unlink /tmp/android/userdata.img
  for disk in os_composite persistent_composite; do
    cp "$ANDROID_HOST_OUT/images/$disk.img" "/tmp/$disk.img"
    chmod u+w "/tmp/$disk.img"
  done
  truncate -s 1M /tmp/android/misc.img
  ln -s "$PWD"/{userdata,metadata,factory_reset_protected}.img /tmp/android/
  export CUTTLEFISH_CONFIG_FILE=/tmp/android/cuttlefish_config.json
  os_disk=/tmp/os_composite.img
  persistent_disk=/tmp/persistent_composite.img
  bios="$ANDROID_HOST_OUT/images/bootloader.crosvm"
else
  instance=cuttlefish/instances/cvd-1
  export CUTTLEFISH_CONFIG_FILE="$PWD/cuttlefish/assembly/cuttlefish_config.json"
  if [[ ! -f $instance/overlay.img ]]; then
    # The image assembler probes the Debian host layout even without TAPs.
    mkdir -p /tmp/usr/bin /tmp/usr/lib/cuttlefish-common/bin
    ln -s "$(readlink -f /usr/bin/env)" /tmp/usr/bin/env
    cat >/tmp/usr/lib/cuttlefish-common/bin/capability_query.py <<'CHECK'
#!/bin/sh
[ "$1" = qemu_cli ] && [ -r /dev/kvm ] && [ -w /dev/kvm ]
CHECK
    chmod +x /tmp/usr/lib/cuttlefish-common/bin/capability_query.py
    mount --bind /tmp/usr /usr
    cat /etc/group >/tmp/groups
    echo 'cvdnetwork:x:0:' >>/tmp/groups
    mount --bind /tmp/groups /etc/group
    # glibc would otherwise resolve cvdnetwork through the host's group cache.
    if [[ -d /run/nscd ]]; then mount -t tmpfs tmpfs /run/nscd; fi

    assemble_cvd "${boot_args[@]}" --system_image_dir="$ANDROID_PRODUCT_OUT" --vm_manager=crosvm \
      --cpus="$cpus" --memory_mb="$mem" \
      --gpu_mode=guest_swiftshader --start_webrtc=false --enable_minimal_mode=true \
      --enable_tap_devices=false --enable_wifi=false --enable_audio=false \
      --resume=true --report_anonymous_usage_stats=n \
      --run_adb_connector=false </dev/null >/dev/null
    umount /etc/group /usr
    if [[ -d /run/nscd ]]; then umount /run/nscd; fi
    if [[ -n ${ANDROID_PREPARE:-} ]]; then exit 0; fi
  fi
  cd "$instance"

  os_disk=overlay.img
  persistent_disk=persistent_composite.img
  bios="$ANDROID_HOST_OUT/etc/bootloader_$(uname -m)/bootloader.crosvm"
fi

# This image addresses the services by fixed hvc index. Unused ports still
# occupy their slots so later channels (including the sensors) stay aligned.
mkfifo /tmp/{keymaster,gatekeeper,oemlock,keymint,jcardsim,weaver,sensors_control,sensors_data}.{in,out}
if [[ -n ${ANDROID_RELEASE:-} ]]; then mkfifo /tmp/locked.{in,out}; fi
serial=()
for i in {1..20}; do
  case $i in
  1) spec=type=sink,console=true ;;
  4) spec=keymaster ;;
  5) spec=gatekeeper ;;
  11) if [[ -n ${ANDROID_RELEASE:-} ]]; then spec=locked; else spec=oemlock; fi ;;
  12) spec=keymint ;;
  14) spec=weaver ;;
  19) spec=sensors_control ;;
  20) spec=sensors_data ;;
  *) spec=type=sink ;;
  esac
  if [[ $spec != type=* ]]; then
    spec="type=file,path=/tmp/$spec.out,input=/tmp/$spec.in"
  fi
  serial+=("--serial=hardware=virtio-console,num=$i,$spec")
done
# x86 bootconfig expects the OS and persistent disks at PCI 00:17.0 and 00:18.0.
if [[ $(uname -m) == x86_64 ]]; then
  serial+=("--serial=hardware=virtio-console,num=21,type=sink")
fi

vsock=/tmp/vsock_3_0
mkdir -p "$vsock"
vhost_device_vsock --vm "guest-cid=3,socket=$vsock/vhost.socket,uds-path=$vsock/vm.vsock" &
backends=("$!")
if [[ -n ${ANDROID_RELEASE:-} ]]; then
  ghaf-android-backend locked &
  backends+=("$!")
else
  socket_vsock_proxy --vhost_user_vsock=true --server_type=tcp --server_tcp_port=6520 \
    --client_type=vsock --client_vsock_port=5555 --client_vsock_id=3 --label=adb &
  backends+=("$!")
fi
if [[ -n ${ANDROID_GIVC_IMAGE:-} ]]; then
  socket_vsock_proxy --vhost_user_vsock=true --server_type=tcp --server_tcp_port=6521 \
    --client_type=vsock --client_vsock_port=9000 --client_vsock_id=3 --label=givc &
  backends+=("$!")
  socat VSOCK-LISTEN:56521,fork 'EXEC:ghaf-android-backend givc,nofork' &
  backends+=("$!")
fi
for backend in secure_env sensors_simulator; do
  ghaf-android-backend "$backend" &
  backends+=("$!")
done

# The pinned Cuttlefish block device fails its bundled seccomp policy.
crosvm run --no-smt --no-usb --core-scheduling=false --disable-sandbox \
  --cpus="$cpus" --mem="$mem" \
  --gpu='displays=[[mode=windowed[720,1348],dpi=[280,280],refresh-rate=60]],backend=2D,pci-address=00:02.0' \
  --pmem=path=hwcomposer-pmem --pmem=path=access-kregistry --pstore=path=pstore,size=2097152 \
  --block=path="$os_disk" --block=path="$persistent_disk" --block=path=sdcard.img "${disks[@]}" \
  --vhost-user=type=vsock,socket="$vsock/vhost.socket",max-queue-size=256 --vhost-user-connect-timeout-ms=10000 \
  --serial=hardware=serial,num=1,type=sink,earlycon=true "${serial[@]}" \
  --bios="$bios" &
vmm=$!
device=127.0.0.1:6520

poweroff_guest() {
  timeout 10 adb -s "$device" shell reboot -p
  wait "$vmm"
  exit 0
}

# For a managed VM, ExecStartPost waits for authenticated health and
# registration. Boot tests and standalone guests use Android's boot property.
if [[ -z ${ANDROID_GIVC_IMAGE:-} || -n ${ANDROID_BOOT_TEST:-} ]]; then
  for ((i = 0; i < 120; ++i)); do
    for pid in "$vmm" "${backends[@]}"; do kill -0 "$pid" || exit 1; done
    if timeout 4 adb connect "$device" >/dev/null &&
      [[ $(timeout 4 adb -s "$device" shell getprop sys.boot_completed 2>/dev/null) == 1 ]]; then
      adb -s "$device" shell 'getprop ro.build.fingerprint; getprop ro.product.cpu.abi; getenforce'
      echo 'sys.boot_completed=1'
      if [[ -n ${ANDROID_BOOT_TEST:-} ]]; then
        case "$(uname -m)" in
        aarch64) abi=arm64-v8a ;;
        x86_64) abi=x86_64 ;;
        *) exit 1 ;;
        esac
        [[ $(adb -s "$device" shell getprop ro.product.cpu.abi) == "$abi" ]]
        [[ $(adb -s "$device" shell getenforce) == Enforcing ]]
        adb -s "$device" shell am start -W com.android.settings/.Settings | grep -Fx 'Status: ok'
        poweroff_guest
      fi
      break
    fi
    sleep 2
  done
  if ((i == 120)); then
    echo 'Android boot timed out' >&2
    exit 1
  fi
  trap poweroff_guest TERM
fi
if [[ -z ${ANDROID_RELEASE:-} && -n ${ANDROID_GUI_CID:-} ]]; then
  socat VSOCK-LISTEN:"$ANDROID_GUI_PORT",fork 'EXEC:ghaf-android-backend adb,nofork' &
  backends+=("$!")
fi
systemd-notify --ready
wait -n "$vmm" "${backends[@]}"
