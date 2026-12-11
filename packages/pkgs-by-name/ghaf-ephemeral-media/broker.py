# SPDX-FileCopyrightText: 2022-2026 TII (SSRC) and the Ghaf contributors
# SPDX-License-Identifier: Apache-2.0

import contextlib
import grp
import json
import logging
import os
import re
import secrets
import select
import shutil
import socket
import stat
import subprocess
import sys
import threading
from pathlib import Path

REQUEST_NAME = re.compile(r"(pdf|image|video|audio)\.[a-zA-Z0-9]{8}\.[a-zA-Z0-9]{1,16}")
logger = logging.getLogger(__name__)


def snapshot(source_fd, destination):
    info = os.fstat(source_fd)
    if not stat.S_ISREG(info.st_mode):
        raise ValueError("expected a regular file")
    with os.fdopen(os.dup(source_fd), "rb") as source, destination.open("wb") as target:
        remaining = info.st_size
        while remaining:
            chunk = source.read(min(1024 * 1024, remaining))
            if not chunk:
                raise ValueError("input file shrank while copying")
            target.write(chunk)
            remaining -= len(chunk)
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
    )


def allocate_session(storage):
    while True:
        cid = str(65536 + secrets.randbelow(2**31 - 65536))
        job = storage / cid
        try:
            job.mkdir(mode=0o750)
        except FileExistsError:
            continue
        os.chown(job, -1, grp.getgrnam("kvm").gr_gid)
        return cid, job


def wait_for_vm(unit):
    pid = int(
        subprocess.check_output(
            ["systemctl", "show", "--property=MainPID", "--value", unit], text=True
        )
    )
    if not pid:
        return
    try:
        fd = os.pidfd_open(pid)
    except ProcessLookupError:
        return
    try:
        poll = select.poll()
        poll.register(fd, select.POLLIN)
        poll.poll()
    finally:
        os.close(fd)


def process_request(connection, source, storage):
    connection.settimeout(30)
    with connection.makefile("rb") as request:
        data = json.loads(request.readline(4096))
    kind, name = data["type"], data["name"]
    match = REQUEST_NAME.fullmatch(name)
    if match is None or kind != match[1]:
        raise ValueError("invalid request name or type")
    share_type = "video" if kind == "audio" else kind
    directory = Path(source["root"]) / share_type / source["name"]
    cid, job = allocate_session(storage)
    unit = f"ephemeral-media-vm@{cid}.service"
    started = False
    try:
        root = job / "root"
        payload = root / kind
        payload.mkdir(parents=True)
        directory_fd = os.open(directory, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        try:
            source_fd = os.open(
                name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=directory_fd
            )
            try:
                snapshot(source_fd, payload / name)
            finally:
                os.close(source_fd)
                with contextlib.suppress(FileNotFoundError, IsADirectoryError):
                    os.unlink(name, dir_fd=directory_fd)
        finally:
            os.close(directory_fd)
        image = job / "input.img"
        make_image(root, image)
        shutil.rmtree(root)
        os.chown(image, -1, grp.getgrnam("kvm").gr_gid)
        image.chmod(0o440)
        logger.info("Opening %s from %s in %s", name, source["name"], unit)
        started = True
        subprocess.run(["systemctl", "start", unit], check=True)
        connection.sendall(b"ok\n")
        connection.close()
        wait_for_vm(unit)
        logger.info("Finished %s", unit)
    finally:
        try:
            if started:
                subprocess.run(["systemctl", "stop", unit], check=True)
        finally:
            shutil.rmtree(job, ignore_errors=True)


def handle_request(connection, address, sources, storage):
    with connection:
        try:
            process_request(connection, sources[str(address[0])], storage)
        except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError):
            logger.exception("Failed to view request from CID %s", address[0])
            try:
                connection.sendall(b"error: could not open file; see host journal\n")
            except OSError:
                pass


def main():
    storage = Path(sys.argv[1])
    sources = json.loads(Path(sys.argv[2]).read_text())
    with socket.socket(fileno=3) as listener:
        while True:
            connection, address = listener.accept()
            threading.Thread(
                target=handle_request,
                args=(connection, address, sources, storage),
                daemon=True,
            ).start()


if __name__ == "__main__":
    logging.basicConfig(level=logging.INFO)
    main()
