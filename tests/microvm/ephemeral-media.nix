# SPDX-FileCopyrightText: 2022-2026 TII (SSRC) and the Ghaf contributors
# SPDX-License-Identifier: Apache-2.0
{
  self,
  lib,
  runCommand,
  python3,
  erofs-utils,
  ghaf-ephemeral-vm,
}:
let
  host =
    (self.nixosConfigurations.intel-laptop-debug.extendModules {
      modules = [
        {
          ghaf.reference.appvms.ephemeralMedia = {
            maxFileSizeBytes = null;
            stagingMaxBytes = 65536;
          };
        }
      ];
    }).config;
  guest = host.microvm.vms.ephemeral-media-vm.evaluatedConfig.config;
  limit = host.ghaf.reference.appvms.ephemeralMedia.maxFileSizeBytes;
in
assert limit == 65536;
assert guest.fileSystems."/media/input".fsType == "erofs";
assert guest.fileSystems."/nix/store".fsType == "erofs";
assert guest.system.etc.overlay.enable && !guest.system.etc.overlay.mutable;
runCommand "ephemeral-media" { nativeBuildInputs = [ erofs-utils ]; } ''
  ${lib.getExe python3} - <<'PY'
  import os, runpy, subprocess
  from pathlib import Path
  from unittest.mock import patch

  prepare = runpy.run_path("${lib.getExe ghaf-ephemeral-vm}")["prepare_input"]
  limit = ${toString limit}
  shared = Path("staging")
  for kind in ("pdf", "image", "audio", "video"):
      directory = shared / ("video" if kind == "audio" else kind) / "gui-vm"
      directory.mkdir(parents=True, exist_ok=True)
      request = directory / f"{kind}.abcdefgh.bin"
      data = os.urandom(limit)
      request.write_bytes(data)
      with patch("grp.getgrnam") as group:
          group.return_value.gr_gid = os.getgid()
          prepare(Path(kind), limit, shared, "gui-vm", request)
      assert not request.exists()
      subprocess.run(["fsck.erofs", f"--extract={kind}/out", f"{kind}/input.img"], check=True)
      assert (Path(kind) / "out" / kind / request.name).read_bytes() == data

  with request.open("wb") as sparse:
      sparse.truncate(limit + 1)
  try:
      prepare(Path("oversize"), limit, shared, "gui-vm", request)
  except ValueError as error:
      assert "exceeds" in str(error)
  else:
      raise AssertionError("oversized sparse file accepted")
  assert not request.exists()
  PY
  touch "$out"
''
