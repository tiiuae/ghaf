# SPDX-FileCopyrightText: 2022-2026 TII (SSRC) and the Ghaf contributors
# SPDX-License-Identifier: Apache-2.0

import contextlib
import grp
import logging
import os
import re
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
from pathlib import Path

MAX_FILE_SIZE = 256 * 1024 * 1024
REQUEST_NAME = re.compile(r"(pdf|image)\.[a-zA-Z0-9]{8}\.[a-zA-Z0-9]{1,16}")
logger = logging.getLogger(__name__)


def snapshot(queue_fd, name, destination):
    fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=queue_fd)
    with os.fdopen(fd, "rb") as source:
        info = os.fstat(source.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_size > MAX_FILE_SIZE:
            raise ValueError("expected a regular file of at most 256 MiB")
        with destination.open("wb") as target:
            remaining = MAX_FILE_SIZE + 1
            while remaining:
                chunk = source.read(min(1024 * 1024, remaining))
                if not chunk:
                    break
                target.write(chunk)
                remaining -= len(chunk)
            if target.tell() > MAX_FILE_SIZE:
                raise ValueError("file grew beyond 256 MiB")
    destination.chmod(0o444)


def make_image(root, image):
    size = sum(path.stat().st_size for path in root.rglob("*") if path.is_file())
    with image.open("wb") as target:
        target.truncate(((size * 11 // 10 + 32 * 1024 * 1024) // 4096 + 1) * 4096)
    subprocess.run(
        [
            "mkfs.ext4",
            "-q",
            "-F",
            "-L",
            "ephemeral-input",
            "-O",
            "^has_journal",
            "-m",
            "0",
            "-d",
            str(root),
            str(image),
        ],
        check=True,
        timeout=60,
    )


def discard(queue_fd, name):
    try:
        os.unlink(name, dir_fd=queue_fd)
    except IsADirectoryError:
        shutil.rmtree(name, dir_fd=queue_fd)
    except FileNotFoundError:
        pass


def process_request(queue_fd, claimed_fd, name, runtime, vm_unit):
    with tempfile.TemporaryDirectory(prefix="job-", dir=runtime / "jobs") as job:
        job = Path(job)
        claim = f"{runtime.name}-{job.name}"
        try:
            os.rename(name, claim, src_dir_fd=queue_fd, dst_dir_fd=claimed_fd)
        except FileNotFoundError:
            return
        try:
            match = REQUEST_NAME.fullmatch(name)
            if match is None:
                raise ValueError("invalid request name")
            subprocess.run(["systemctl", "stop", vm_unit], check=True)
            root = job / "root"
            payload = root / match[1]
            payload.mkdir(parents=True)
            snapshot(claimed_fd, claim, payload / name)
        finally:
            discard(claimed_fd, claim)
        image = runtime / "input.img"
        try:
            make_image(root, image)
            shutil.rmtree(root)
            os.chown(image, -1, grp.getgrnam("kvm").gr_gid)
            image.chmod(0o440)
            subprocess.run(["systemctl", "reset-failed", vm_unit], check=False)
            subprocess.run(["systemctl", "start", "--wait", vm_unit], check=True)
        finally:
            # The backing image must outlive crosvm, including a failed start.
            subprocess.run(["systemctl", "stop", vm_unit], check=True)
            image.unlink(missing_ok=True)


def main():
    runtime = Path(sys.argv[1])
    vm_unit = sys.argv[2]
    for queue in sys.argv[3:]:
        fd = os.open(queue, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        with contextlib.ExitStack() as stack:
            stack.callback(os.close, fd)
            claimed_fd = os.open(
                Path(queue).parent / "claimed",
                os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW,
            )
            stack.callback(os.close, claimed_fd)
            while names := sorted(os.listdir(fd)):
                for name in names:
                    try:
                        process_request(fd, claimed_fd, name, runtime, vm_unit)
                    except (OSError, ValueError, subprocess.SubprocessError):
                        logger.exception("Failed to view request %s", name)


if __name__ == "__main__":
    logging.basicConfig(level=logging.INFO)
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    main()
