# SPDX-FileCopyrightText: 2022-2026 TII (SSRC) and the Ghaf contributors
# SPDX-License-Identifier: Apache-2.0

import contextlib
import fcntl
import grp
import os
import re
import shutil
import stat
import subprocess
import sys
from pathlib import Path

INPUT_DIRECTORIES = {"pdf": "pdf", "image": "image", "video": "video", "audio": "video"}
REQUEST_NAME = re.compile(r"([a-z][a-z0-9-]*)\.[a-zA-Z0-9]{8}\.[a-zA-Z0-9]{1,16}")


def snapshot(source_fd, destination, max_size):
    info = os.fstat(source_fd)
    if not stat.S_ISREG(info.st_mode):
        raise ValueError("expected a regular file")
    if max_size is not None and info.st_size > max_size:
        raise ValueError(f"media file exceeds the {max_size}-byte limit")
    with os.fdopen(os.dup(source_fd), "rb") as source, destination.open("wb") as target:
        remaining = info.st_size
        while remaining:
            chunk = source.read(min(1024 * 1024, remaining))
            if not chunk:
                raise ValueError("input file shrank while copying")
            target.write(chunk)
            remaining -= len(chunk)
    destination.chmod(0o444)
    return info.st_size


def make_image(root, image, size):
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
    )


@contextlib.contextmanager
def request_directory(file, shared_root, source_name):
    match = REQUEST_NAME.fullmatch(file.name)
    if match is None or match[1] not in INPUT_DIRECTORIES:
        raise ValueError("invalid request name or type")
    kind = match[1]
    directory = shared_root / INPUT_DIRECTORIES[kind] / source_name
    if file.parent != directory:
        raise ValueError("file is outside the source VM shared folder")
    directory_fd = os.open(directory, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        yield directory_fd, kind
    finally:
        os.close(directory_fd)


def remove_request(directory_fd, name):
    with contextlib.suppress(FileNotFoundError, IsADirectoryError):
        os.unlink(name, dir_fd=directory_fd)


def prepare_input(job, max_size, shared_root, source_name, file):
    job.mkdir(mode=0o700)
    root = job / "root"
    with request_directory(file, shared_root, source_name) as (directory_fd, kind):
        payload = root / kind
        payload.mkdir(parents=True)
        payload.chmod(0o755)
        try:
            source_fd = os.open(
                file.name,
                os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK,
                dir_fd=directory_fd,
            )
            try:
                size = snapshot(source_fd, payload / file.name, max_size)
            finally:
                os.close(source_fd)
        finally:
            remove_request(directory_fd, file.name)
    image = job / "input.img"
    make_image(root, image, size)
    shutil.rmtree(root)
    group = grp.getgrnam("kvm").gr_gid
    os.chown(image, -1, group)
    image.chmod(0o440)
    os.chown(job, -1, group)
    job.chmod(0o750)


def start_session(runtime, cids, runner, shared_root, source_name, file):
    with request_directory(file, shared_root, source_name) as (directory_fd, _):
        try:
            for cid in cids:
                # Keep the availability check and unit submission atomic across requests.
                lock_fd = os.open(
                    runtime / f"{cid}.lock", os.O_CREAT | os.O_WRONLY, 0o600
                )
                with os.fdopen(lock_fd, "w") as lock:
                    try:
                        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    except BlockingIOError:
                        continue
                    unit = f"ephemeral-media-{cid}.service"
                    existing = subprocess.check_output(
                        ["systemctl", "list-units", "--all", "--no-legend", unit]
                    )
                    if existing.strip():
                        continue
                    subprocess.run(
                        [
                            "systemd-run",
                            f"--unit={unit}",
                            "--collect",
                            f"--setenv=EPHEMERAL_XDG_ROOT={shared_root}",
                            f"--setenv=EPHEMERAL_SOURCE={source_name}",
                            f"--setenv=EPHEMERAL_FILE={file}",
                            "--",
                            runner,
                        ],
                        check=True,
                    )
                    return
            raise RuntimeError("all disposable media sessions are in use")
        except Exception:
            with contextlib.suppress(OSError):
                remove_request(directory_fd, file.name)
            raise


def main():
    mode, *args, shared_root, source_name, file = sys.argv[1:]
    request = (Path(shared_root), source_name, Path(file))
    if mode == "prepare":
        job, limit = args
        prepare_input(Path(job), None if limit == "unlimited" else int(limit), *request)
    elif mode == "start":
        runtime, cids, runner = args
        start_session(Path(runtime), cids.split(","), runner, *request)
    else:
        raise ValueError("unknown ephemeral media command")


if __name__ == "__main__":
    main()
