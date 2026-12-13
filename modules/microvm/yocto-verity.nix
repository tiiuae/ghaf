# SPDX-FileCopyrightText: 2022-2026 TII (SSRC) and the Ghaf contributors
# SPDX-License-Identifier: Apache-2.0
{
  pkgs,
  kernel,
  rootfs,
}:
let
  native = pkgs.buildPackages;
  # Append the tree to vda so the data and credential disk numbers stay fixed.
  # Only the authenticated host store supplies the table to the guest initrd.
  image =
    native.runCommand "yocto-verity.img"
      {
        nativeBuildInputs = [ native.cryptsetup ];
        outputs = [
          "out"
          "table"
        ];
      }
      ''
        cp ${rootfs} "$out"
        chmod u+w "$out"
        truncate -s %4096 "$out"
        # Small Yocto ext4 images use 1 KiB blocks. The data device must allow reads of that size.
        blocks=$(( $(stat -c %s "$out") / 4096 ))
        salt=$(sha256sum "$out" | cut -d' ' -f1)
        veritysetup format --no-superblock --data-block-size=1024 --salt="$salt" --hash=sha256 \
          --root-hash-file=digest "$out" tree
        cat tree >> "$out"
        veritysetup verify --no-superblock --data-block-size=1024 --salt="$salt" --hash=sha256 \
          --data-blocks="$((blocks * 4))" --hash-offset="$((blocks * 4096))" "$out" "$out" "$(cat digest)"
        printf '0 %s verity 1 /dev/vda /dev/vda 1024 4096 %s %s sha256 %s %s 1 panic_on_corruption\n' \
          "$((blocks * 8))" "$((blocks * 4))" "$blocks" "$(cat digest)" "$salt" > "$table"
      '';
  modules = pkgs.makeModulesClosure {
    kernel = kernel.modules;
    rootModules = [ "dm-verity" ];
    firmware = native.emptyDirectory;
  };
  busybox = pkgs.pkgsStatic.busybox;
  init = native.writeTextFile {
    name = "yocto-verity-init";
    executable = true;
    text = ''
      #!${busybox}/bin/sh
      set -eu
      export PATH=${busybox}/bin
      mkdir -p /dev /proc /sys /newroot
      mount -t devtmpfs devtmpfs /dev
      exec </dev/console >/dev/console 2>&1
      mount -t proc proc /proc
      mount -t sysfs sysfs /sys
      ${pkgs.kmod}/bin/modprobe dm-verity
      while [ ! -b /dev/vda ]; do sleep 0.1; done
      ${pkgs.lvm2.bin}/bin/dmsetup create yocto-root --readonly --noudevsync --table "$(cat ${image.table})"
      mount -t ext4 -o ro,noload /dev/dm-0 /newroot
      for fs in dev sys proc; do
        mount --move "/$fs" "/newroot/$fs"
      done
      exec switch_root /newroot /sbin/init
    '';
  };
in
{
  inherit image;
  initrd = native.makeInitrd {
    name = "yocto-verity-initrd";
    contents = [
      {
        object = init;
        symlink = "/init";
      }
      {
        object = modules;
        suffix = "/lib/modules";
        symlink = "/lib/modules";
      }
    ];
  };
}
