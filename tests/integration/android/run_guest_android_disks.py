#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Boot a guest on an Android release's system disk.

The release is the small one tests/support/android/android_release_fixture.py
assembles with the producer's own tools. The host checks it, and makes the
instance's folders, with the library both launchers use, and the guest, the
Linux kernel on the test root filesystem, sees exactly the layout the release
describes: the system disk is read-only, holds the layout's partitions at the
layout's offsets and sizes, each partition hashes to the layout's sha256, and
the bytes after its image are zero. After the guest has run, the library
still accepts the disk and it is the release's bytes. The guest's /data and
/metadata are darwinfs folders, which run_darwinfs.py covers.

The contract is darwin/device/block/README.md.
"""

from __future__ import annotations
# Standalone runners must not leave source-adjacent bytecode caches.
__import__("sys").dont_write_bytecode = True

import argparse
import hashlib
import json
import pathlib
import re
import subprocess
import sys
import tempfile

REPOSITORY = pathlib.Path(__file__).resolve().parents[3]
sys.path.insert(0, str(REPOSITORY / "tests" / "integration" / "support"))

from guest import Guest  # noqa: E402

FIXTURE = REPOSITORY / "tests" / "support" / "android" / "android_release_fixture.py"
SECTOR = 512
# The guest names its disks in the order of the arguments: the root filesystem
# is ubd0 and the system disk ubd1.
SYSTEM_DEVICE = "ubdb"
GPT_WARNING = re.compile(
    r"GPT:|Alternate GPT|Primary GPT|invalid partition|corrupt", re.IGNORECASE
)


class Failures:
    def __init__(self) -> None:
        self.lines: list[str] = []

    def expect(self, condition: bool, message: str) -> None:
        if not condition:
            self.lines.append(message)

    def raise_if_any(self, boot: str) -> None:
        if self.lines:
            raise RuntimeError(
                f"{boot}: " + "; ".join(self.lines)
            )


def tool(disk_tool: pathlib.Path, *arguments: object) -> subprocess.CompletedProcess:
    return subprocess.run(
        [str(disk_tool), *map(str, arguments)],
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        timeout=120,
    )


def tool_must_succeed(disk_tool: pathlib.Path, *arguments: object) -> dict[str, str]:
    result = tool(disk_tool, *arguments)
    if result.returncode != 0:
        raise RuntimeError(
            f"android_disk_tool {arguments[0]} failed ({result.returncode}): "
            f"{result.stderr.strip()}"
        )
    return dict(line.split("=", 1) for line in result.stdout.splitlines())


def sha256_file(path: pathlib.Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()


def system_expectation(layout: dict) -> tuple[int, dict[str, dict]]:
    system = layout["system_disk"]
    return system["size_bytes"] // SECTOR, {
        partition["name"]: partition for partition in system["partitions"]
    }


def partitions_of(guest: Guest, device: str) -> dict[str, tuple[str, int, int]]:
    """name -> (device node, start sector, size in sectors), from sysfs."""
    output = guest.check_command(
        f"for p in /sys/block/{device}/{device}[0-9]*; do n=${{p##*/}}; "
        'printf "%s %s %s %s\\n" "$n" "$(cat $p/start)" "$(cat $p/size)" '
        '"$(sed -n s/^PARTNAME=//p $p/uevent)"; done',
        30,
    )
    found = {}
    for line in output.splitlines():
        fields = line.split()
        if len(fields) == 4 and fields[0].startswith(device):
            found[fields[3]] = (fields[0], int(fields[1]), int(fields[2]))
    return found


def sysfs_number(guest: Guest, path: str) -> int:
    return int(guest.check_command(f"cat {path}", 30).strip().splitlines()[-1])


def check_system_disk(guest: Guest, layout: dict, failures: Failures) -> None:
    sectors, expected = system_expectation(layout)
    failures.expect(
        sysfs_number(guest, f"/sys/block/{SYSTEM_DEVICE}/size") == sectors,
        "the system disk has the wrong size",
    )
    failures.expect(
        sysfs_number(guest, f"/sys/block/{SYSTEM_DEVICE}/ro") == 1,
        "the system disk is not read-only",
    )
    found = partitions_of(guest, SYSTEM_DEVICE)
    failures.expect(
        set(found) == set(expected),
        f"the system disk's partitions are {sorted(found)}, "
        f"expected {sorted(expected)}",
    )
    for name, partition in expected.items():
        if name not in found:
            continue
        node, start, size = found[name]
        failures.expect(
            (start, size)
            == (partition["start_bytes"] // SECTOR, partition["size_bytes"] // SECTOR),
            f"{name} is at sector {start} for {size}",
        )
        image = partition["image_bytes"]
        digest = guest.check_command(
            f"head -c {partition['size_bytes']} /dev/{node} | sha256sum", 60
        ).split()[0]
        failures.expect(digest == partition["sha256"], f"{name} hashes to {digest}")
        stray = guest.check_command(
            f"tail -c +{image + 1} /dev/{node} | tr -d '\\0' | wc -c", 60
        ).strip().splitlines()[-1]
        failures.expect(stray == "0", f"{name} has {stray} nonzero bytes of padding")
    node = found.get("system", ("", 0, 0))[0]
    if node:
        written = guest.run_command(
            f"dd if=/dev/zero of=/dev/{node} bs=4096 count=1 conv=notrunc "
            "oflag=direct",
            30,
        )
        failures.expect(
            written.return_code != 0, "a write to the system disk succeeded"
        )


def boot(
    emulator: pathlib.Path,
    rootfs: pathlib.Path,
    system_disk: str,
    engine: str,
) -> Guest:
    return Guest(
        emulator,
        rootfs,
        "1G",
        "tmpfs",
        ("ncpus=1", f"ubd1r={system_disk}"),
        init_shell=True,
        engine=engine,
    )


def power_off(guest: Guest, label: str) -> None:
    if not guest.shutdown(60):
        raise RuntimeError(f"{label}: the guest did not power off")
    if guest.return_code != 0:
        raise RuntimeError(
            f"{label}: the emulator exited with status {guest.return_code}"
        )


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--emulator", required=True, type=pathlib.Path)
    parser.add_argument("--rootfs", required=True, type=pathlib.Path)
    parser.add_argument("--engine", choices=("jit", "gadgets"), default="jit")
    parser.add_argument("--disk-tool", required=True, type=pathlib.Path)
    parser.add_argument("--android-root", required=True, type=pathlib.Path)
    arguments = parser.parse_args()
    emulator = arguments.emulator.resolve()
    rootfs = arguments.rootfs.resolve()
    disk_tool = arguments.disk_tool.resolve()

    with tempfile.TemporaryDirectory(prefix="uml-android-disks-") as scratch:
        root = pathlib.Path(scratch).resolve()
        subprocess.run(
            [
                sys.executable, "-B", str(FIXTURE),
                "--android-root", str(arguments.android_root.resolve()),
                "--output", str(root / "fixture"),
            ],
            check=True,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            timeout=120,
        )
        release = root / "fixture" / "release"
        instance = root / "instance"
        instance.mkdir()
        folders = (instance / "data", instance / "metadata")
        layout = json.loads((release / "guest/partition-layout.json").read_text())
        system_hash = layout["system_disk"]["sha256"]

        disks = tool_must_succeed(disk_tool, "check", release, *folders)
        system_disk = disks["system-disk"]
        if sha256_file(pathlib.Path(system_disk)) != system_hash:
            raise RuntimeError("the release's system disk is not the layout's")
        if not all(folder.is_dir() for folder in folders):
            raise RuntimeError("the library did not make the instance's folders")

        with boot(emulator, rootfs, system_disk, arguments.engine) as guest:
            guest.boot_to_shell(180)
            failures = Failures()
            check_system_disk(guest, layout, failures)
            warnings = GPT_WARNING.findall(guest.output())
            failures.expect(not warnings, f"the kernel reported {warnings}")
            failures.raise_if_any("boot")
            power_off(guest, "boot")
        print("boot: the system disk is the layout's, read-only")

        tool_must_succeed(disk_tool, "check", release, *folders)
        if sha256_file(pathlib.Path(system_disk)) != system_hash:
            raise RuntimeError("the guest changed the system disk")
        print("host: the guest left the system disk valid")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
