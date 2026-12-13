# SPDX-FileCopyrightText: 2026 TII (SSRC) and the Ghaf contributors
# SPDX-License-Identifier: Apache-2.0

import json
import shutil
import sys
from pathlib import Path


def field(data, pos, tag):
    # Absolute preparation paths can push both protobuf lengths past 127.
    if data[pos] != tag:
        raise ValueError("unexpected disk component")
    pos += 1
    size = 0
    for shift in range(0, 35, 7):
        byte = data[pos]
        pos += 1
        size |= (byte & 0x7F) << shift
        if byte < 128:
            if pos + size > len(data):
                raise ValueError("truncated disk component")
            return data[pos : pos + size], pos + size
    raise ValueError("invalid disk component length")


base, layout, dest = map(Path, sys.argv[1:])
key = (base / "etc/cvd_rsa4096.avbpubkey").read_bytes()
(loader_path,) = (base / "etc").glob("bootloader_*/bootloader.crosvm")
loader = loader_path.read_bytes()
if loader.count(key) != 1:
    raise ValueError("unexpected Cuttlefish bootloader key layout")
(dest / "bootloader.crosvm").write_bytes(
    loader.replace(key, Path("public.avbpubkey").read_bytes())
)

# Keep the GPT offsets, replacing absolute build paths.
for disk in ("os", "persistent"):
    for side in ("header", "footer"):
        shutil.copyfile(
            layout / f"{disk}_composite_gpt_{side}.img",
            dest / f"{disk}_composite_gpt_{side}.img",
        )
    filename = f"{disk}_composite.img"
    data = (layout / filename).read_bytes()
    header = b"composite_disk\x1d\x08\x02"
    if not data.startswith(header):
        raise ValueError("unknown composite disk format")
    result = bytearray(header)
    pos = len(header)
    while data[pos] == 0x12:
        component, pos = field(data, pos, 0x12)
        original, end = field(component, 0, 0x0A)
        name = Path(original.decode()).name
        if name == "bootconfig":
            name = "bootconfig.img"
        offset = component[end:].removesuffix(b"\x18\x01")
        path = ("/tmp/android/" + name).encode()
        component = bytes([10, len(path)]) + path + offset
        if name in (
            "userdata.img",
            "metadata.img",
            "misc.img",
            "factory_reset_protected.img",
        ):
            component += b"\x18\x01"
        elif not (dest / name).is_file():
            raise ValueError(f"unrecognized component {name}")
        if len(component) >= 128:
            raise ValueError("unexpected normalized component length")
        result += bytes([18, len(component)]) + component
    if data[pos] != 0x18:
        raise ValueError("missing disk length")
    (dest / filename).write_bytes(result + data[pos:])

cfg = json.loads((layout / "cuttlefish_config.json").read_text())
cfg["root_dir"] = "/tmp/android"
instance = cfg["instances"]["1"]
instance["instance_dir"] = "/tmp/android"
instance.pop("adb_host_port", None)
instance.pop("adb_ip_and_port", None)
(dest / "cuttlefish_config.json").write_text(json.dumps(cfg))
