#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 TII (SSRC) and the Ghaf contributors
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail
export LC_ALL=C
key=$(realpath "$2")
cd "$1"
openssl dgst -sha256 -verify "$key" -signature SHA256SUMS.sig SHA256SUMS >&2
files=(*.img bootloader.crosvm cuttlefish_config.json)
if [[ -e userdata.id ]]; then files+=(userdata.id); fi
sha256sum -- "${files[@]}" | cmp SHA256SUMS -

# Preserve the first release's marker across explicitly compatible updates.
if [[ -e userdata.id ]]; then
  id=$(<userdata.id)
  [[ $id =~ ^[0-9a-f]{64}$ ]]
  printf '%s  SHA256SUMS\n' "$id"
else
  sha256sum SHA256SUMS
fi
