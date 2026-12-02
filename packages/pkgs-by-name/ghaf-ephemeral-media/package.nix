# SPDX-FileCopyrightText: 2022-2026 TII (SSRC) and the Ghaf contributors
# SPDX-License-Identifier: Apache-2.0
{
  lib,
  runCommand,
  python3,
}:
runCommand "ghaf-ephemeral-media"
  {
    meta.mainProgram = "ghaf-ephemeral-media-open";
  }
  ''
    mkdir -p "$out/bin"
    for script in open broker; do
      target="$out/bin/ghaf-ephemeral-media-$script"
      printf '%s\n' '#!${lib.getExe python3}' > "$target"
      cat ${./.}/"$script.py" >> "$target"
      chmod +x "$target"
    done
  ''
