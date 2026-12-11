# SPDX-FileCopyrightText: 2022-2026 TII (SSRC) and the Ghaf contributors
# SPDX-License-Identifier: Apache-2.0

import json
import socket
import sys

with socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM) as connection:
    connection.connect((socket.VMADDR_CID_HOST, 2300))
    connection.sendall(
        json.dumps({"type": sys.argv[1], "name": sys.argv[2]}).encode() + b"\n"
    )
    with connection.makefile("rb") as response:
        result = response.readline(4096)
    if result != b"ok\n":
        sys.exit(
            result.decode(errors="replace").strip() or "media service disconnected"
        )
