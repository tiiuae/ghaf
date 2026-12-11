#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 TII (SSRC) and the Ghaf contributors
# SPDX-License-Identifier: Apache-2.0
# Guest command strings are evaluated by bash on the target VM.
# shellcheck disable=SC2016
set -euo pipefail

usage() {
  cat <<'HELP'
Run on the debug Ghaf host with sudo, guest SSH access and a logged-in GUI user.
For debug password login, set GHAF_TEST_PASSWORD_FILE to a root-owned 0600 file
containing the ghaf password for SSH and sudo. The default uses SSH keys.
  test-device.sh online
  test-device.sh share-reuse                      (start with an empty inventory)
  test-device.sh usb-attached --confirm-authorized VID:PID
  test-device.sh usb-detached VID:PID
  test-device.sh usb-skip                         (no approved test peripheral)
  test-device.sh reboot-offline --confirm-reboot   (disconnect upstream first)
  test-device.sh offline                          (after boot and GUI login/unlock)
  test-device.sh offline-updated                  (after booting an updated base with upstream still disconnected)
  test-device.sh delete-reinstall                 (restore upstream first)
  test-device.sh interrupt-delete --confirm-reboot
  test-device.sh recovered                        (after boot and GUI login)
  test-device.sh cleanup
After reboot, recreate the password file if it was in /run.
HELP
}
fail() {
  echo "FAIL: $*" >&2
  exit 1
}
[[ ${1:-} != --help ]] || {
  usage
  exit
}
[[ $# -ge 1 && $EUID == 0 ]] || {
  usage
  exit 2
}
phase=$1
shift
state=/persist/runtime-appvm-acceptance
root=/persist/runtime-appvm
images=/persist/storagevm
apps=(galculator mousepad)
slots=(rtapp-1-vm rtapp-2-vm)
ctl() { ghaf-runtime-appvm "$@"; }
assigned() { ctl list | jq -er --arg app "$1" '.apps[] | select(.id == $app and .state == "installed") | .vm'; }
boot_id() { cat /proc/sys/kernel/random/boot_id; }
check_host_base() {
  local base backing path
  base=$(cat /etc/ghaf/runtime-appvm/base-revision)
  [[ -f $base ]] || fail "base manifest missing: $base"
  if jq -e '.system == "aarch64-linux"' /etc/ghaf/runtime-appvm/config.json >/dev/null || [[ -b /dev/mapper/nix-store ]]; then
    [[ -b /dev/mapper/nix-store ]] || fail "expected the AGX verity store"
    backing=/dev/mapper/nix-store
    for path in /nix/store "$base" $(jq -er '.[] | .pmem // .erofs' "$base"); do
      [[ $(findmnt -rn -T "$path" -t erofs -O ro -o SOURCE | sort -u) == "$backing" ]] ||
        fail "$path is outside the verified host store"
    done
    LC_ALL=C veritysetup status "$backing" | grep -Eq '^[[:space:]]*status:[[:space:]]+verified$' ||
      fail "host Nix store failed dm-verity verification"
  fi
}

if ! command -v jq >/dev/null; then
  for candidate in /nix/store/*-jq-*/bin/jq; do
    if [[ -x $candidate ]] && "$candidate" --version >/dev/null 2>&1; then
      export PATH="${candidate%/jq}:$PATH"
      break
    fi
  done
  command -v jq >/dev/null || fail "put a native jq executable on PATH"
fi

auth_dir=
if [[ -n ${GHAF_TEST_PASSWORD_FILE:-} ]]; then
  [[ -f $GHAF_TEST_PASSWORD_FILE && ! -L $GHAF_TEST_PASSWORD_FILE && -s $GHAF_TEST_PASSWORD_FILE ]] ||
    fail "GHAF_TEST_PASSWORD_FILE must name a nonempty regular file"
  [[ $(stat -c '%u:%a' -- "$GHAF_TEST_PASSWORD_FILE") == 0:600 ]] ||
    fail "GHAF_TEST_PASSWORD_FILE must be owned by root with mode 0600"
  auth_dir=$(mktemp -d /run/ghaf-runtime-test-ssh.XXXXXX)
  trap 'rm -rf -- "$auth_dir"' EXIT
  cat >"$auth_dir/askpass" <<'ASKPASS'
#!/bin/sh
IFS= read -r password < "$GHAF_TEST_PASSWORD_FILE" || [ -n "$password" ] || exit 1
printf '%s\n' "$password"
ASKPASS
  chmod 0700 "$auth_dir/askpass"
fi

remote() {
  local vm=$1 script=$2
  shift 2
  if [[ -n ${GHAF_TEST_PASSWORD_FILE:-} ]]; then
    "$auth_dir/askpass" | SSH_ASKPASS="$auth_dir/askpass" SSH_ASKPASS_REQUIRE=force \
      setsid --wait ssh -T -o BatchMode=no -o ConnectTimeout=30 -o NumberOfPasswordPrompts=1 \
      -o PreferredAuthentications=password -o PubkeyAuthentication=no \
      -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$auth_dir/known_hosts" \
      "ghaf@$vm" "$(printf '%q ' sudo -S -p '' bash -euo pipefail -c "exec </dev/null; $script" test "$@")"
    return
  fi
  local login=()
  [[ -z ${SUDO_USER:-} || $SUDO_USER == root ]] || login=(sudo -u "$SUDO_USER")
  "${login[@]}" ssh -o BatchMode=yes -o ConnectTimeout=5 "ghaf@$vm" \
    "$(printf '%q ' sudo -n bash -euo pipefail -c "$script" test "$@")"
}
gui() {
  remote gui-vm '
    session=$(loginctl show-seat seat0 -p ActiveSession --value)
    [[ -n $session ]] || { echo "Log in on gui-vm seat0 first" >&2; exit 1; }
    user=$(loginctl show-session "$session" -p Name --value)
    class=$(loginctl show-session "$session" -p Class --value)
    active=$(loginctl show-session "$session" -p Active --value)
    locked=$(loginctl show-session "$session" -p LockedHint --value)
    if [[ -z $user || $user == cosmic-greeter || ( $class != user && $class != user-early ) || $active != yes || $locked != no ]]; then
      echo "Log in and unlock gui-vm seat0 (user=$user class=$class active=$active locked=$locked)" >&2
      exit 1
    fi
    uid=$(id -u "$user")
    for socket in "/run/user/$uid"/wayland-*; do
      if [[ -S "$socket" && $(stat -c %u "$socket") == "$uid" ]]; then
        exec sudo -H -u "$user" env XDG_RUNTIME_DIR="/run/user/$uid" WAYLAND_DISPLAY="${socket##*/}" bash -euo pipefail -c "$1" test "${@:2}"
      fi
    done
    exit 1' "$@"
}
retry() {
  local i
  for ((i = 0; i < ${retry_attempts:-30}; i++)); do
    if "$@"; then return; fi
    sleep 2
  done
  fail "timed out waiting for $*"
}
check_audio_capture() (
  local slot=$1 source=$2
  # Publish a private test signal so the capture check never needs room audio.
  remote audio-vm 'systemd-run --quiet --collect --expand-environment=no --unit="$1" -p User=pipewire -p RuntimeMaxSec=45 \
    -E PATH=/run/current-system/sw/bin -E PIPEWIRE_RUNTIME_DIR=/run/pipewire /run/current-system/sw/bin/bash -c "$2" tone "$1" "$3"' \
    "$source" 'LC_ALL=C awk "$2" | pw-cat -p --raw --rate=8000 --channels=1 --format=u8 --target=0 \
      -P "{media.class=Audio/Source node.name=$1 priority.session=1 node.virtual=true}" -' \
    'BEGIN { for (i=0; i<240000; i++) printf "%c", 128 + 40*sin(i*2*3.14159/8) }'
  trap 'remote audio-vm "systemctl stop $source.service"' EXIT
  retry_attempts=5 retry remote "$slot" 'sudo -iu appuser pactl list short sources | cut -f2 | grep -Fx "$1"' "$source"
  remote "$slot" '
    # head closes the pipe after two seconds; the final sample check detects short reads.
    set +o pipefail
    timeout 8 sudo -iu appuser parec --device="$1" --raw --format=u8 --rate=8000 --channels=1 2>/dev/null |
      head -c 16000 | od -An -v -tu1 | awk "$2"' "$source" '
    { for (i=1; i<=NF; i++) {
        if ($i > 143 && !high) { high=1; cycles++ }
        if ($i < 113) high=0
        samples++
    } }
    END { exit !(samples == 16000 && cycles >= 1800 && cycles <= 2050) }'
  echo "PASS: $slot captured the 1 kHz AudioVM test source"
)
launcher() {
  # Host CLI changes reach the desktop on the five-minute fallback timer.
  retry_attempts=165 retry gui 'file="${XDG_DATA_HOME:-$HOME/.local/share}/applications/ghaf-runtime-$1.desktop"
       if [[ $2 = present ]]; then grep -Fqx "Exec=/run/current-system/sw/bin/ghaf-runtime-store launch $1" "$file"; else [[ ! -e $file ]]; fi' "$@"
}
window() { gui 'lswt -c at' | grep -iF "$1 ·" | grep -iF "$2" >/dev/null; }
process() {
  remote "$1" 'pgrep -o -u appuser -f "/bin/[.]?$1([- ]|$)"' "$2"
}
live() {
  local i slot app windows
  gui 'command -v lswt >/dev/null'
  for i in 0 1; do
    app=${apps[i]} slot=${slots[i]}
    [[ $(assigned "$app") == "$slot" ]] || fail "$app mapping"
    ctl launch "$app"
    retry process "$slot" "$app"
    retry window "${slot%-vm}" "$app"
    launcher "$app" present
  done
  windows=$(gui 'lswt -c at')
  for i in 0 1; do
    process "${slots[i]}" "${apps[i]}"
    remote "${slots[i]}" 'cmp /etc/givc/ca-cert.pem /run/ghaf-runtime-request/ca-cert.pem'
    grep -iF "${slots[i]%-vm} ·" <<<"$windows" | grep -iF "${apps[i]}" >/dev/null
  done
}
disk_paths() {
  printf '%s\n' "$images/givc/$1.img" "$images/img/$1.img" "$images/img/$1-store.img" "$images/homes/$1-home.img"
}
check_running_base() {
  local slot=$1 manifest pmem erofs group pid cid
  manifest=$(cat /etc/ghaf/runtime-appvm/base-revision)
  pmem=$(jq -r --arg slot "$slot" '.[$slot].pmem // empty' "$manifest")
  erofs=$(jq -r --arg slot "$slot" '.[$slot].erofs // empty' "$manifest")
  group=$(systemctl show -p ControlGroup --value "microvm@$slot")
  [[ -n $group ]] || fail "no cgroup for $slot"
  rm -f -- "$state/$slot.cid"
  while read -r pid; do
    [[ -r /proc/$pid/cmdline ]] || continue
    tr '\0' '\n' <"/proc/$pid/cmdline" >"$state/args"
    if { [[ -n $pmem ]] && awk -v arg="/nix/store:paths=$pmem" '$0=="--pmem-ext2" {getline; if ($0==arg) ok=1} END{exit !ok}' "$state/args"; } ||
      { [[ -n $erofs ]] && awk -v base="$erofs" 'index($0,base ",")==1 && /,ro=true(,|$)/ {ok=1} END{exit !ok}' "$state/args"; }; then
      cid=$(awk '$0=="--vsock" {getline; print; exit}' "$state/args")
      [[ $cid =~ ^[0-9]+$ ]] || continue
      echo "$cid" >"$state/$slot.cid"
      break
    fi
  done <"/sys/fs/cgroup$group/cgroup.procs"
  [[ -s $state/$slot.cid ]] || fail "$slot does not run with its configured read-only store"
}
live_identity() {
  local slot=$1 disk backend
  for disk in "$images/img/$slot.img" "$images/img/$slot-store.img" "$images/givc/$slot.img"; do
    [[ $(blkid -p -s TYPE -o value "$disk") == ext4 ]] || fail "unformatted slot disk $disk"
  done
  check_running_base "$slot"
  backend=$(jq -er --arg slot "$slot" '.[$slot] | keys | .[]' "$(cat /etc/ghaf/runtime-appvm/base-revision)")
  retry remote "$slot" '
    lower=$(findmnt -rn -M /nix/store -t overlay -o OPTIONS | tr , "\n" | sed -n "s/^lowerdir=//p" | sort -u)
    test "${lower//\/sysroot/}" = /nix/.ro-store:/nix/.rw-store/app-lower
    if [[ $1 == pmem ]]; then
      findmnt -rn -S /dev/pmem0 -M /nix/.ro-store -t ext4 -O ro >/dev/null
    else
      findmnt -rn -M /nix/.ro-store -t erofs -O ro >/dev/null
    fi
    findmnt -rn -M /nix/.rw-store -t ext4 -O rw >/dev/null
    address=$(ip -o -4 addr show scope global | awk "NR==1 {print \$4}" | grep .)
    cert=$(sha256sum /run/givc/cert.pem | cut -d" " -f1)
    printf "%s\n" "$address" "$cert"
  ' "$backend" >"$state/$slot.identity"
}
cert() { remote "$1" 'sha256sum /run/givc/cert.pem | cut -d" " -f1'; }
owned() {
  local expected
  expected=$(tail -1 "$state/$2.identity")
  [[ $expected =~ ^[0-9a-f]{64}$ ]] || fail "no saved test certificate for $1"
  [[ $(assigned "$1") == "$2" ]] || fail "unexpected mapping for $1"
  [[ $(cert "$2") == "$expected" ]] || fail "unexpected credential for $1"
}
marker() {
  remote "$1" 'cat "/home/appuser/$1"' "$token"
}
deleted() {
  local slot=${slots[0]} path
  ctl list | jq -e '.apps[] | select(.id=="galculator") | .vm==null and .state=="available"' >/dev/null
  if systemctl is-active --quiet "microvm@$slot"; then fail "$slot still running"; fi
  while read -r path; do [[ ! -e $path ]] || fail "$path survived deletion"; done < <(disk_paths "$slot")
  [[ ! -e $root/enabled/$slot && ! -e $root/requests/$slot && ! -e $root/responses/$slot && ! -e $root/trust/$slot ]]
  if ctl launch galculator; then fail "deleted app launched"; fi
  launcher galculator absent
  [[ $(cat "$images/shared/shares/Unsafe $slot share/$token") == "$token" ]]
  gui 'test "$(cat "/Shares/Unsafe $1 share/$2")" = "$2"' "$slot" "$token"
}
reinstall() {
  local slot=${slots[0]} old
  old=$(tail -1 "$state/$slot.identity")
  if [[ -n ${auth_dir:-} && -s $auth_dir/known_hosts ]]; then
    ssh-keygen -R "$slot" -f "$auth_dir/known_hosts" >/dev/null
  fi
  ctl install galculator
  [[ $(assigned galculator) == "$slot" ]]
  live_identity "$slot"
  [[ $(tail -1 "$state/$slot.identity") != "$old" ]] || fail "reinstallation reused the old certificate"
  remote "$slot" 'test ! -e "/home/appuser/$1"; test -f "/home/appuser/Unsafe share/$1"' "$token"
  remote "$slot" 'sudo -u appuser tee "/home/appuser/$1" >/dev/null <<<"$2"' "$token" "$slot"
}
offline_cache() {
  remote "$1" '
    urls=$(nix config show substituters)
    test -n "$urls"
    command -v curl >/dev/null
    for url in $urls; do
      case $url in
        http://*|https://*)
          if curl -sS -o /dev/null --max-time 5 "${url%/}/nix-cache-info" 2>/dev/null; then
            echo "Cache reachable: $url" >&2; exit 1
          fi ;;
        *) exit 1 ;;
      esac
    done'
}

if [[ $phase == share-reuse ]]; then
  [[ $# == 0 && ! -e $state ]] || fail "expected an unused test device"
  ctl list | jq -e 'all(.apps[]; .vm == null)' >/dev/null
  slot=${slots[0]}
  token="ghaf-share-test-$(cat /proc/sys/kernel/random/uuid)"
  ctl install galculator
  [[ $(assigned galculator) == "$slot" ]]
  remote "$slot" 'sudo -u appuser tee "/home/appuser/Unsafe share/$1" >/dev/null <<<"$1"' "$token"
  ctl delete galculator
  ctl install mousepad
  [[ $(assigned mousepad) == "$slot" ]]
  if [[ -n ${auth_dir:-} ]]; then ssh-keygen -R "$slot" -f "$auth_dir/known_hosts" >/dev/null; fi
  remote "$slot" 'cd "/home/appuser/Unsafe share"; test -z "$(ls -A)"; sudo -u appuser tee "$1" >/dev/null <<<"mousepad"' "$token"
  gui 'files=(/Shares/"Archived galculator ($1) "*/"$2"); [[ ${#files[@]} == 1 && $(cat "${files[0]}") == "$2" ]]' "$slot" "$token"
  ctl delete mousepad
  ctl install mousepad
  if [[ -n ${auth_dir:-} ]]; then ssh-keygen -R "$slot" -f "$auth_dir/known_hosts" >/dev/null; fi
  remote "$slot" 'test "$(cat "/home/appuser/Unsafe share/$1")" = mousepad; rm -- "/home/appuser/Unsafe share/$1"' "$token"
  ctl delete mousepad
  archive=("$images/shared/shares/Archived galculator ($slot) "*/"$token")
  [[ ${#archive[@]} == 1 && $(cat "${archive[0]}") == "$token" ]]
  rm -- "${archive[0]}"
  rmdir -- "${archive[0]%/*}" 2>/dev/null || true
  echo "PASS: a different app gets an empty share and the GUI retains the original file"
  exit
fi

if [[ $phase == online ]]; then
  [[ $# == 0 && ! -e $state ]] || fail "acceptance state already exists or unexpected arguments"
  mountpoint -q /persist
  check_host_base
  jq -e '.slots[:2]==["rtapp-1-vm","rtapp-2-vm"]' /etc/ghaf/runtime-appvm/config.json >/dev/null
  ctl list | jq -e 'all(.apps[]; .vm == null) and ([.apps[].id] | contains(["galculator","mousepad"]))' >/dev/null
  gui 'command -v lswt >/dev/null'
  for slot in "${slots[@]}"; do
    while read -r path; do [[ ! -e $path ]] || fail "existing slot disk $path"; done < <(disk_paths "$slot")
  done
  install -d -m 0700 "$state"
  cp /etc/ghaf/runtime-appvm/base-revision "$state/base-revision"
  token="ghaf-acceptance-$(cat /proc/sys/kernel/random/uuid)"
  echo "$token" >"$state/token"
  for app in "${apps[@]}"; do
    ctl check "$app" | jq -e '.availability=="available" and .enoughSpace and .slotAvailable' >/dev/null
    ctl install "$app"
  done
  for slot in "${slots[@]}"; do
    live_identity "$slot"
    remote "$slot" 'readlink /nix/var/nix/profiles/ghaf-runtime-app' >"$state/$slot.output"
    remote "$slot" 'nix-store --query --requisites "$1" | while read -r path; do
      file=/nix/.ro-store/${path##*/}
      if [[ -e $file || -L $file ]]; then echo "$path"; fi
    done' "$(<"$state/$slot.output")" | LC_ALL=C sort -u >"$state/$slot.base-deps"
    remote "$slot" '
      sudo -u appuser tee "/home/appuser/$1" >/dev/null <<<"$2"
      printf "%s" "$2" >"/nix/.rw-store/$1"
      curl -fsS --max-time 15 https://cache.nixos.org/nix-cache-info >/dev/null' "$token" "$slot"
    if jq -e '.system == "x86_64-linux"' /etc/ghaf/runtime-appvm/config.json >/dev/null; then
      client="ghaf-acceptance-$slot"
      remote "$slot" 'LC_ALL=C awk "$1" | sudo -iu appuser pacat --client-name="$2" --playback --raw --format=u8 --rate=8000 --channels=1' \
        'BEGIN { for (i=0; i<96000; i++) printf "%c", 128 + 18*sin(i*2*3.14159*440/8000) }' "$client" &
      tone=$!
      routed=false
      for _ in {1..12}; do
        if remote audio-vm 'sudo -u pipewire env PIPEWIRE_RUNTIME_DIR=/run/pipewire pw-dump' |
          jq -e --arg name "$client" '
            [.[] | select(.type == "PipeWire:Interface:Node")] as $nodes |
            [$nodes[] | select(.info.props["application.name"] == $name) | .id] as $streams |
            [$nodes[] | select(.info.props["media.class"] == "Audio/Sink") | .id] as $sinks |
            any(.[]; .type == "PipeWire:Interface:Link" and .info.state == "active" and
              (.info["output-node-id"] as $out | $streams | index($out) != null) and
              (.info["input-node-id"] as $in | $sinks | index($in) != null))' >/dev/null; then
          routed=true
          break
        fi
        sleep 0.3
      done
      wait "$tone"
      "$routed" || fail "AudioVM did not route the $slot stream to an output sink"
      echo "PASS: AudioVM linked $slot playback to an active output sink"
    fi
  done
  if jq -e '.system == "x86_64-linux"' /etc/ghaf/runtime-appvm/config.json >/dev/null; then
    check_audio_capture "${slots[0]}" "$token"
  fi
  for part in 1 2; do
    [[ $(sed -n "${part}p" "$state/${slots[0]}.identity") != "$(sed -n "${part}p" "$state/${slots[1]}.identity")" ]] || fail "shared IP or credential"
  done
  ! cmp -s "$state/${slots[0]}.cid" "$state/${slots[1]}.cid" || fail "shared vsock CID"
  for slot in "${slots[@]}"; do
    [[ $(marker "$slot") == "$slot" && $(remote "$slot" 'cat "/nix/.rw-store/$1"' "$token") == "$slot" ]]
  done
  remote "${slots[0]}" 'sudo -u appuser tee "/home/appuser/Unsafe share/$1" >/dev/null <<<"$1"' "$token"
  live
  echo "PASS: distinct CIDs, IPs, credentials, private markers, read-only guest stores, network, concurrent application windows and launchers"
  exit
fi
[[ -s $state/token ]] || fail "run online on this host first"
token=$(cat "$state/token")
if [[ $phase == offline-updated ]]; then
  if cmp -s "$state/base-revision" /etc/ghaf/runtime-appvm/base-revision; then fail "expected a changed AppVM base"; fi
else
  expected=$state/base-revision
  if [[ -f $state/verified-updated-base ]]; then expected=$state/verified-updated-base; fi
  cmp -s "$expected" /etc/ghaf/runtime-appvm/base-revision || fail "AppVM base changed; run offline-updated to verify it"
fi
case $phase in
usb-skip)
  [[ $# == 0 ]]
  echo "SKIP: USB attachment and release (no approved test peripheral)"
  exit
  ;;
usb-attached | usb-detached)
  if [[ $phase == usb-attached ]]; then
    [[ ${1:-} == --confirm-authorized ]] || fail "attach the approved test device to Galculator first"
    shift
  fi
  [[ $# == 1 && $1 =~ ^[0-9a-f]{4}:[0-9a-f]{4}$ ]] || fail "expected lowercase VID:PID"
  for i in 0 1; do owned "${apps[i]}" "${slots[i]}"; done
  for slot in "${slots[@]}"; do
    count=$(remote "$slot" 'for d in /sys/bus/usb/devices/*; do
        [[ -r $d/idVendor && -r $d/idProduct ]] || continue
        echo "$(cat "$d/idVendor"):$(cat "$d/idProduct")"; done' | awk -v id="$1" '$0==id {n++} END{print n+0}')
    want=0
    [[ $phase != usb-attached || $slot != "${slots[0]}" ]] || want=1
    [[ $count == "$want" ]] || fail "$slot has $count matching USB devices, expected $want"
  done
  ;;
reboot-offline)
  [[ $# == 1 && $1 == --confirm-reboot ]] || fail "reboot requires --confirm-reboot"
  for i in 0 1; do owned "${apps[i]}" "${slots[i]}"; done
  for slot in "${slots[@]}"; do offline_cache "$slot"; done
  boot_id >"$state/offline-boot"
  sync
  systemctl reboot
  ;;
offline | offline-updated)
  [[ $# == 0 && -s $state/offline-boot && $(boot_id) != "$(cat "$state/offline-boot")" ]] || fail "expected a reboot"
  check_host_base
  if [[ $phase == offline-updated ]]; then
    removed=0
    for i in "${!slots[@]}"; do
      slot=${slots[i]}
      [[ $(assigned "${apps[i]}") == "$slot" ]] || fail "${apps[i]} mapping"
      ghaf-runtime-slot start "$slot"
      check_running_base "$slot"
      retry remote "$slot" true
      offline_cache "$slot"
      remote "$slot" '
        test "$(readlink /nix/var/nix/profiles/ghaf-runtime-app)" = "$1"
        test "$(readlink /nix/.rw-store/app-lower)" = app-base/store
        nix-store --query --requisites "$1" | while read -r path; do
          [[ -e $path || -L $path ]] || exit 1
          name=${path##*/}
          for layer in /nix/.ro-store /nix/.rw-store/store; do
            [[ ! -e $layer/$name && ! -L $layer/$name ]] || continue 2
          done
          [[ -e /nix/.rw-store/app-lower/$name || -L /nix/.rw-store/app-lower/$name ]] || exit 1
          echo "$path"
        done' "$(<"$state/$slot.output")" | LC_ALL=C sort -u >"$state/$slot.from-snapshot"
      LC_ALL=C comm -12 "$state/$slot.base-deps" "$state/$slot.from-snapshot" >"$state/$slot.removed"
      if [[ -s $state/$slot.removed ]]; then
        removed=1
        echo "$slot uses a dependency removed from the base: $(head -1 "$state/$slot.removed")"
      fi
    done
    [[ $removed == 1 ]] || fail "no app dependency moved from the old base to the private snapshot"
  fi
  live
  for i in "${!slots[@]}"; do
    slot=${slots[i]}
    owned "${apps[i]}" "$slot"
    offline_cache "$slot"
    [[ $(marker "$slot") == "$slot" ]]
  done
  if [[ $phase == offline-updated ]]; then
    cp /etc/ghaf/runtime-appvm/base-revision "$state/verified-updated-base.new"
    mv -T "$state/verified-updated-base.new" "$state/verified-updated-base"
  fi
  ;;
delete-reinstall)
  [[ $# == 0 ]]
  owned galculator "${slots[0]}"
  owned mousepad "${slots[1]}"
  pid=$(process "${slots[1]}" mousepad)
  ctl delete galculator
  deleted
  [[ $(process "${slots[1]}" mousepad) == "$pid" && $(marker "${slots[1]}") == "${slots[1]}" ]]
  window rtapp-2 mousepad
  reinstall
  live
  ;;
interrupt-delete)
  [[ $# == 1 && $1 == --confirm-reboot ]] || fail "reboot requires --confirm-reboot"
  owned galculator "${slots[0]}"
  owned mousepad "${slots[1]}"
  # Pause the real deletion at the slot lock, after its durable 'deleting' write.
  exec 9>"/run/lock/ghaf-runtime-${slots[0]}.lock"
  flock -x 9
  systemd-run --quiet --collect --expand-environment=no --unit=ghaf-test-delete-galculator "$(command -v ghaf-runtime-appvm)" delete galculator
  retry jq -e '.galculator.state=="deleting"' "$root/applications.json"
  systemctl stop ghaf-test-delete-galculator.service
  if ctl launch galculator; then fail "app launched during deletion"; fi
  boot_id >"$state/delete-boot"
  sync
  systemctl reboot
  ;;
recovered)
  [[ $# == 0 && -s $state/delete-boot && $(boot_id) != "$(cat "$state/delete-boot")" ]] || fail "expected a reboot"
  deleted
  ctl launch mousepad
  retry process "${slots[1]}" mousepad
  owned mousepad "${slots[1]}"
  [[ $(marker "${slots[1]}") == "${slots[1]}" ]]
  reinstall
  live
  ;;
cleanup)
  [[ $# == 0 ]]
  for i in 0 1; do owned "${apps[i]}" "${slots[i]}"; done
  for app in "${apps[@]}"; do
    ctl delete "$app"
    launcher "$app" absent
  done
  rm -- "$images/shared/shares/Unsafe ${slots[0]} share/$token"
  rm -r -- "$state"
  ;;
*)
  usage
  exit 2
  ;;
esac
echo "PASS: $phase"
