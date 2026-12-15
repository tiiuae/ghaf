# SPDX-FileCopyrightText: 2022-2026 TII (SSRC) and the Ghaf contributors
# SPDX-License-Identifier: Apache-2.0
{ pkgs }:
let
  rootfs = pkgs.runCommand "yocto-fixture.ext4" { nativeBuildInputs = [ pkgs.e2fsprogs ]; } ''
    mkfs.ext4 -q -b 1024 -F "$out" 4097
  '';
  inherit
    (import ../modules/microvm/yocto-verity.nix {
      inherit pkgs rootfs;
      kernel = pkgs.linux;
    })
    image
    ;
in
pkgs.runCommand "yocto-verity-test" { nativeBuildInputs = [ pkgs.cryptsetup ]; } ''
  read -r _ sectors _ _ _ _ dataSize hashSize blocks tree _ digest salt _ _ <${image.table}
  test "$dataSize" -le 1024
  test "$((sectors * 512))" = "$((blocks * dataSize))"
  cmp -n "$(stat -c %s ${rootfs})" ${rootfs} ${image}

  verify() {
    veritysetup verify --no-superblock --salt="$salt" --data-block-size="$dataSize" \
      --hash-block-size="$hashSize" --data-blocks="$blocks" --hash-offset="$((tree * hashSize))" \
      "$1" "$1" "$digest"
  }
  verify ${image}
  cp ${image} damaged
  chmod u+w damaged
  # Change the ext4 magic without touching the appended hash tree.
  printf '\0' | dd of=damaged bs=1 seek=1080 conv=notrunc status=none
  if verify damaged; then
    echo "corrupted guest root passed verification" >&2
    exit 1
  fi
  touch "$out"
''
