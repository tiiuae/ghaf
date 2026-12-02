# SPDX-FileCopyrightText: 2022-2026 TII (SSRC) and the Ghaf contributors
# SPDX-License-Identifier: Apache-2.0
{
  lib,
  runCommand,
  python3,
}:
runCommand "ghaf-ephemeral-vm"
  {
    meta.mainProgram = "ghaf-ephemeral-vm-open";
  }
  ''
    mkdir -p "$out/bin"
    target="$out/bin/ghaf-ephemeral-vm-open"
    printf '%s\n' '#!${lib.getExe python3}' > "$target"
    cat ${./open.py} >> "$target"
    chmod +x "$target"
  ''
