# SPDX-FileCopyrightText: 2022-2026 TII (SSRC) and the Ghaf contributors
# SPDX-License-Identifier: Apache-2.0

import ctypes
import os
import subprocess
import sys


def wait_for_viewer(command):
    # COSMIC Reader daemonizes before connecting to Wayland; keep Waypipe alive.
    libc = ctypes.CDLL(None, use_errno=True)
    if libc.prctl(36, 1, 0, 0, 0) != 0:  # PR_SET_CHILD_SUBREAPER
        error = ctypes.get_errno()
        raise OSError(error, os.strerror(error))
    result = 0
    with subprocess.Popen(command) as child:
        while True:
            try:
                pid, status = os.wait()
            except ChildProcessError:
                break
            code = os.waitstatus_to_exitcode(status)
            if pid == child.pid:
                child.returncode = code
            if code:
                result = code if code > 0 else 128 - code
    return result


if __name__ == "__main__":
    sys.exit(wait_for_viewer(sys.argv[1:]))
