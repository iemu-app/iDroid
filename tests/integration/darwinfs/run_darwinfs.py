#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Boot darwinfs_init.c on the Android kernel and check a host directory.

The Android product runs a user build, so its own image gives no shell that
may mount. This runner builds the freestanding darwinfs_init.cpp as the
guest's /init, with the flags of uml_add_freestanding_cxx_payload, puts it in a kernelless v4 boot image in the init_boot partition of an
APFS clone of the release's system disk, boots that copy with
--host-directory=fstest=SHARE, and checks the share from the host once the
guest has powered off. Two coherent mounts then check what each sees of the
other's changes, and while the guest runs a coherent mount whose names and
attributes would last ten minutes, the runner changes the share under it
once the guest says it is ready: the guest sees the change only because the
launcher reports the runner's changes to it (FSEvents).

    tests/integration/darwinfs/run_darwinfs.py --emulator BIN \\
        --release RELEASE --work DIR --share DIR --cxx CLANG++
"""
from __future__ import annotations

__import__("sys").dont_write_bytecode = True

import argparse
import json
import os
import shutil
import struct
import subprocess
import sys
import threading
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
TIMEOUT_SECONDS = 300
PAGE = 4096
MAPPED = 4 * PAGE


def build_init(cxx: str, work: Path) -> bytes:
    out = work / "init"
    subprocess.run([cxx, "--target=aarch64-unknown-linux-gnu", "-std=c++20",
                    "-O2", "-Wall", "-Wextra", "-Werror", "-march=armv8-a",
                    "-ffreestanding", "-fno-exceptions", "-fno-rtti",
                    "-fno-stack-protector", "-fno-asynchronous-unwind-tables",
                    "-nostdlib", "-static", "-fuse-ld=lld", "-Wl,-e,_start",
                    "-Wl,-s", str(HERE / "darwinfs_init.cpp"), "-o", str(out)],
                   check=True, timeout=120)
    return out.read_bytes()


def cpio(entries: list[tuple[str, int, bytes]]) -> bytes:
    data = bytearray()

    def add(name: str, mode: int, payload: bytes, inode: int) -> None:
        encoded = name.encode() + b"\0"
        fields = (inode, mode, 0, 0, 1, 0, len(payload), 0, 0, 0, 0,
                  len(encoded), 0)
        data.extend(("070701" + "".join(f"{v:08x}" for v in fields)).encode())
        data.extend(encoded)
        data.extend(b"\0" * (-len(data) % 4))
        data.extend(payload)
        data.extend(b"\0" * (-len(data) % 4))

    for inode, (name, mode, payload) in enumerate(entries, 1):
        add(name, mode, payload, inode)
    add("TRAILER!!!", 0, b"", 0)
    return bytes(data)


def boot_image(ramdisk: bytes) -> bytes:
    """A kernelless v4 boot image, as darwin/device/block/android_boot reads."""
    header = bytearray(4096)
    header[0:8] = b"ANDROID!"
    struct.pack_into("<IIII", header, 8, 0, len(ramdisk), 0, 1584)
    struct.pack_into("<I", header, 40, 4)
    return bytes(header) + ramdisk


def make_release(source: Path, target: Path, image: bytes) -> None:
    if target.exists():
        shutil.rmtree(target)
    for relative in ("release-manifest.json", "boot/kernel-command-line.txt",
                     "guest/partition-layout.json"):
        (target / relative).parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(source / relative, target / relative)
    disk = target / "guest/system.img"
    subprocess.run(["cp", "-c", str(source / "guest/system.img"), str(disk)],
                   check=True, timeout=120)
    layout = json.loads((source / "guest/partition-layout.json").read_text())
    partition = next(p for p in layout["system_disk"]["partitions"]
                     if p["name"] == "init_boot")
    if len(image) > partition["size_bytes"]:
        raise SystemExit("the boot image does not fit init_boot")
    with disk.open("r+b") as handle:
        handle.seek(partition["start_bytes"])
        handle.write(image + b"\0" * (partition["size_bytes"] - len(image)))


def make_share(share: Path) -> None:
    if share.exists():
        shutil.rmtree(share)
    share.mkdir(parents=True)
    (share / "hostfile.txt").write_text("from-host\n")
    (share / "hostmap.bin").write_bytes(b"o" * MAPPED)
    os.symlink("/etc", share / "escape")


def attribute(path: Path, name: str) -> bytes | None:
    out = subprocess.run(["xattr", "-px", name, str(path)], capture_output=True,
                         text=True, check=False, stdin=subprocess.DEVNULL,
                         timeout=30)
    return bytes.fromhex("".join(out.stdout.split())) if out.returncode == 0 else None


def host_checks(share: Path) -> int:
    d = share / "d"
    metadata = attribute(d / "f", "com.kernarium.guest.stat")
    label = attribute(d / "f", "com.kernarium.guest.x.security.selinux")
    checks = [
        (d.is_dir() and not d.is_symlink(), "d is a host directory"),
        ((d / "link").is_file() and not (d / "link").is_symlink() and
         (d / "link").read_bytes() == b"f",
         "the guest's link is a host file holding its target"),
        (metadata is not None and len(metadata) == 20 and metadata[0] == 1 and
         struct.unpack_from("<IIII", metadata, 4)[1:3] == (1000, 1001),
         "the guest's owner is in the host file's metadata"),
        (label is not None and label.rstrip(b"\0") == b"u:object_r:test:s0",
         "the SELinux label is a host attribute"),
        ((d / "f").stat().st_mode & 0o777 == 0o600,
         "the host file stays private to the host user"),
        ((share / "done").read_text() == "ok\n", "the guest's last file"),
        ((d / "map").read_bytes()[:26] == b"abcdefghijklmnopqrstuvwxyz",
         "mapped writes reached the host file"),
        ((share / "dirty").read_bytes() ==
         b"H" * PAGE + b"G" * PAGE + b"H" * 2 * PAGE,
         "a dirty mapping's page and the other writer's are the host file"),
        ((share / "closed").read_bytes()[:4] == b"Zooo",
         "close wrote a mapped page back"),
        ((share / "log").read_bytes() == b"123",
         "appends from two mounts"),
        ((share / "hostmap.bin").read_bytes() == b"n" * MAPPED,
         "the host's rewrite of a mapped file stands"),
    ]
    for ok, name in checks:
        print(f"[{'PASS' if ok else 'FAIL'}] host: {name}")
    return sum(1 for ok, _ in checks if not ok)


def change_share(share: Path, deadline: float) -> None:
    """Once the guest says it is ready, change the share under it."""
    while time.monotonic() < deadline:
        if (share / "ready").exists():
            (share / "hostfile.txt").write_text("changed by host\n")
            with (share / "hostmap.bin").open("r+b") as mapped:
                mapped.write(b"n" * MAPPED)
            (share / "gone.txt").unlink(missing_ok=True)
            (share / "later.txt").write_text("late\n")
            (share / "pushed.txt").write_text("")
            (share / "host-done").write_text("")
            return
        time.sleep(0.05)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--emulator", type=Path, required=True,
                        help="the macos-android17 uml-darwin-android17")
    parser.add_argument("--release", type=Path, required=True,
                        help="an installed Android release")
    parser.add_argument("--work", type=Path, required=True,
                        help="scratch directory for the test release and the instance's folders")
    parser.add_argument("--share", type=Path, required=True,
                        help="the shared directory")
    parser.add_argument("--cxx", default="clang++",
                        help="a clang++ that targets aarch64 Linux with lld")
    options = parser.parse_args()

    work = options.work.resolve()
    work.mkdir(parents=True, exist_ok=True)
    ramdisk = cpio([("dev", 0o040755, b""), ("mnt", 0o040755, b""),
                    ("proc", 0o040755, b""),
                    ("init", 0o100755, build_init(options.cxx, work))])
    release = work / "release"
    make_release(options.release.resolve(), release, boot_image(ramdisk))
    share = options.share.resolve()
    make_share(share)
    command = [str(options.emulator), f"--android-release={release}",
               f"--android-data-folder={work / 'data'}",
               f"--android-metadata-folder={work / 'metadata'}",
               "ncpus=2", "mem=1G",
               f"--host-directory=fstest={share}"]
    changer = threading.Thread(
        target=change_share,
        args=(share, time.monotonic() + TIMEOUT_SECONDS), daemon=True)
    changer.start()
    result = subprocess.run(command, capture_output=True, text=True,
                            timeout=TIMEOUT_SECONDS, stdin=subprocess.DEVNULL,
                            check=False)
    output = result.stdout + result.stderr
    lines = [line.split("fstest: ", 1)[1] for line in output.splitlines()
             if "fstest: " in line]
    for line in lines:
        print(line)
    results = [line for line in lines if line.startswith("RESULT")]
    if not results:
        print("\n".join(output.splitlines()[-30:]))
        return 1
    guest_failed = int(results[-1].split("fail=")[1])
    host_failed = host_checks(share)
    return 1 if guest_failed or host_failed else 0


if __name__ == "__main__":
    sys.exit(main())
