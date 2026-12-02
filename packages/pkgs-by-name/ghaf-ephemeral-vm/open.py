# SPDX-FileCopyrightText: 2022-2026 TII (SSRC) and the Ghaf contributors
# SPDX-License-Identifier: Apache-2.0

import contextlib
import fcntl
import grp
import os
import re
import stat
import subprocess
import sys
import tarfile
from pathlib import Path

INPUT_DIRECTORIES = {"pdf": "pdf", "image": "image", "video": "video", "audio": "video"}
REQUEST_NAME = re.compile(r"([a-z][a-z0-9-]*)\.[a-zA-Z0-9]{8}\.[a-zA-Z0-9]{1,16}")


def make_image(source, name, image, max_size):
    info = os.fstat(source.fileno())
    if not stat.S_ISREG(info.st_mode):
        raise ValueError("expected a regular file")
    if info.st_size > max_size:
        raise ValueError(f"media file exceeds the {max_size}-byte limit")

    # Supply only the validated name and size, never the source VM's metadata.
    entry = tarfile.TarInfo(name)
    entry.size = info.st_size
    entry.mode = 0o444
    cmd = [
        "mkfs.erofs",
        "--quiet",
        "--tar=f",
        "--sort=none",
        "-L",
        "ephemeral-input",
        image,
    ]
    with (
        subprocess.Popen(cmd, stdin=subprocess.PIPE) as mkfs,
        tarfile.open(fileobj=mkfs.stdin, mode="w|") as archive,
    ):
        archive.addfile(entry, source)
    if mkfs.returncode:
        raise subprocess.CalledProcessError(mkfs.returncode, cmd)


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
    image = job / "input.img"
    with request_directory(file, shared_root, source_name) as (directory_fd, kind):
        try:
            source_fd = os.open(
                file.name,
                os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK,
                dir_fd=directory_fd,
            )
            with os.fdopen(source_fd, "rb") as source:
                make_image(source, f"{kind}/{file.name}", image, max_size)
        finally:
            remove_request(directory_fd, file.name)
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
        prepare_input(Path(job), int(limit), *request)
    elif mode == "start":
        runtime, cids, runner = args
        start_session(Path(runtime), cids.split(","), runner, *request)
    else:
        raise ValueError("unknown ephemeral media command")


if __name__ == "__main__":
    main()
