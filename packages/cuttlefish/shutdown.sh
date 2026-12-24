#!/bin/sh
# SPDX-FileCopyrightText: 2026 TII (SSRC) and the Ghaf contributors
# SPDX-License-Identifier: Apache-2.0
set -eu
[ -n "${MAINPID:-}" ] || exit 0
kill -TERM "$MAINPID"
while kill -0 "$MAINPID" 2>/dev/null; do /run/current-system/sw/bin/sleep 0.2; done
