#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Check that an Android guest's /data on darwinfs keeps what it is given.

The runner clones a prepared instance that keeps /data in its directory
(boot_android.py --host-data), then boots it --rounds times. In every boot it
runs darwinfs_stress.cpp as the shell user in /data/local/tmp: the program
first checks the files the last round left against that round's manifest,
then changes them under concurrent readers, checks them against its model,
writes a new manifest and syncs. While it runs, the host suspends the guest
through its management console and wakes it --suspends times, as the
application does when it leaves the foreground. Between boots, with the guest
powered off, the runner hashes the same files in the instance's directory on
the host and compares them with the manifest. The last boot only checks.

    tests/integration/darwinfs/run_android_integrity.py --emulator BIN \\
        --release RELEASE --source-instance DIR --work-instance DIR
"""
from __future__ import annotations

__import__("sys").dont_write_bytecode = True

import argparse
import json
import os
import pathlib
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time

HERE = pathlib.Path(__file__).resolve().parent
REPOSITORY = HERE.parents[2]
BOOT = REPOSITORY / "tools" / "boot_android.py"
GUEST_DIRECTORY = "/data/local/tmp/darwinfs-stress"
GUEST_PROGRAM = "/data/local/tmp/darwinfs_stress"
BOOT_SECONDS = 1200
STRESS_SECONDS = 900
POWER_OFF_SECONDS = 300
# The management console (darwin/device/mconsole): one datagram each way.
MAGIC, VERSION, DATA = 0xCAFEBABE, 2, 512
SUSPEND_BUSY = "Suspend failed: -16"
SUSPEND_SECONDS = 10.0
HOLD_SECONDS = 2.0


def build_stress(cxx: str, work: pathlib.Path) -> pathlib.Path:
    out = work / "darwinfs_stress"
    subprocess.run([cxx, "--target=aarch64-unknown-linux-gnu", "-std=c++20",
                    "-O2", "-Wall", "-Wextra", "-Werror", "-march=armv8-a",
                    "-ffreestanding", "-fno-exceptions", "-fno-rtti",
                    "-fno-stack-protector", "-fno-asynchronous-unwind-tables",
                    "-nostdlib", "-static", "-fuse-ld=lld", "-Wl,-e,_start",
                    "-Wl,-s", str(HERE / "darwinfs_stress.cpp"), "-o", str(out)],
                   check=True, timeout=120, stdin=subprocess.DEVNULL)
    return out


def clone_instance(source: pathlib.Path, work: pathlib.Path) -> None:
    if not (source / "data").is_dir():
        raise SystemExit(f"{source} keeps no /data in its directory")
    if work.exists():
        shutil.rmtree(work)
    work.mkdir(parents=True)
    subprocess.run(["cp", "-c", str(source / "data.img"), str(work / "data.img")],
                   check=True, stdin=subprocess.DEVNULL)
    (work / "data.img").chmod(0o600)
    subprocess.run(["cp", "-c", "-R", "-p", str(source / "data"), str(work / "data")],
                   check=True, stdin=subprocess.DEVNULL)
    shutil.copyfile(source / "instance.json", work / "instance.json")


def fnv(data: bytes) -> int:
    value = 0xcbf29ce484222325
    for byte in data:
        value = ((value ^ byte) * 0x100000001b3) & 0xffffffffffffffff
    return value


def host_check(work: pathlib.Path) -> int:
    """The host's copies of the files the guest's manifest names."""
    directory = work / "data" / GUEST_DIRECTORY.removeprefix("/data/")
    manifest = directory / "manifest"
    if not manifest.is_file():
        print("[FAIL] host: no manifest")
        return 1
    failed = 0
    entries = manifest.read_text().splitlines()
    for entry in entries:
        name, size, digest = entry.split()
        try:
            data = (directory / name).read_bytes()
        except FileNotFoundError:
            print(f"[FAIL] host: {name} is missing")
            failed += 1
            continue
        if len(data) != int(size) or fnv(data) != int(digest, 16):
            print(f"[FAIL] host: {name} has {len(data)} bytes, "
                  f"the guest's model {size}")
            failed += 1
    if failed:
        print(f"[FAIL] host: {failed} of {len(entries)} files differ from "
              "the guest's manifest")
    else:
        print(f"[PASS] host: {len(entries)} files match the guest's manifest")
    return failed


class Guest:
    def __init__(self, options: argparse.Namespace, console: pathlib.Path):
        self.serial = f"127.0.0.1:{options.adb_port}"
        self.console = console.open("ab")
        # The emulator puts its console's socket in TMPDIR, whose path a
        # socket address must keep short.
        self.private = pathlib.Path(tempfile.mkdtemp(prefix="dfs-"))
        command = [sys.executable, str(BOOT), "--emulator", str(options.emulator),
                   "--release", str(options.release),
                   "--instance", str(options.work_instance),
                   "--adb-port", str(options.adb_port), "--adb-timeout", "900",
                   "--display", "vnc", "--vnc-port", str(options.vnc_port),
                   "--audio-output", "null", "--cpus", str(options.cpus)]
        self.process = subprocess.Popen(
            command, cwd=REPOSITORY, stdin=subprocess.DEVNULL,
            stdout=self.console, stderr=subprocess.STDOUT,
            env={**os.environ, "TMPDIR": str(self.private)})

    def console_request(self, command: str, seconds: float = 30) -> tuple[int, str]:
        """One management console request: the reply's error flag and text."""
        sockets = list(self.private.glob("uml-kern*/mconsole"))
        if len(sockets) != 1:
            return 1, f"{len(sockets)} console sockets"
        endpoint = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
        reply = self.private / "mc"
        try:
            reply.unlink(missing_ok=True)
            endpoint.bind(str(reply))
            data = command.encode()
            endpoint.sendto(struct.pack("<III", MAGIC, VERSION, len(data))
                            + data.ljust(DATA, b"\0"), str(sockets[0]))
            endpoint.settimeout(seconds)
            try:
                answer = endpoint.recv(12 + DATA)
            except socket.timeout:
                return 1, "no reply"
            error, _, length = struct.unpack_from("<III", answer)
            return error, answer[12:12 + length].decode(errors="replace").rstrip("\0")
        finally:
            endpoint.close()
            reply.unlink(missing_ok=True)

    def suspend_and_wake(self) -> str | None:
        """The host's suspend, asked again while the guest is busy, a hold,
        and the wake; the failure, or None."""
        deadline = time.monotonic() + SUSPEND_SECONDS
        while True:
            error, text = self.console_request("suspend", deadline - time.monotonic())
            if not error or not text.startswith(SUSPEND_BUSY) or time.monotonic() > deadline:
                break
            time.sleep(0.25)
        if error or "suspended" not in text:
            return f"suspend: {text!r}"
        time.sleep(HOLD_SECONDS)
        error, text = self.console_request("wake")
        if error or "running" not in text:
            return f"wake: {text!r}"
        return None

    def shell(self, command: str, timeout: int = 60) -> subprocess.CompletedProcess:
        return subprocess.run(["adb", "-s", self.serial, "shell", command],
                              capture_output=True, text=True, timeout=timeout,
                              stdin=subprocess.DEVNULL)

    def wait_booted(self) -> bool:
        deadline = time.monotonic() + BOOT_SECONDS
        while time.monotonic() < deadline and self.process.poll() is None:
            try:
                if self.shell("getprop sys.boot_completed", 20).stdout.strip() == "1":
                    return True
            except subprocess.TimeoutExpired:
                pass
            time.sleep(5)
        return False

    def power_off(self) -> int:
        try:
            try:
                self.shell("reboot -p", 30)
            except subprocess.TimeoutExpired:
                pass
            try:
                return self.process.wait(timeout=POWER_OFF_SECONDS)
            except subprocess.TimeoutExpired:
                self.process.terminate()
                return self.process.wait(timeout=60)
        finally:
            self.console.close()
            shutil.rmtree(self.private, ignore_errors=True)


def guest_round(options: argparse.Namespace, program: pathlib.Path,
                round_index: int, operations: int) -> int:
    guest = Guest(options, options.work_instance / "console.log")
    try:
        if not guest.wait_booted():
            print(f"[FAIL] round {round_index}: the guest did not boot")
            return 1
        push = subprocess.run(["adb", "-s", guest.serial, "push", str(program),
                               GUEST_PROGRAM], capture_output=True, text=True,
                              timeout=120, stdin=subprocess.DEVNULL)
        if push.returncode != 0:
            print(f"[FAIL] round {round_index}: adb push: {push.stderr.strip()}")
            return 1
        started = time.monotonic()
        suspends: list[str | None] = []

        def suspend_during_stress() -> None:
            for _ in range(options.suspends if operations else 0):
                time.sleep(3.0)
                suspends.append(guest.suspend_and_wake())

        suspender = threading.Thread(target=suspend_during_stress, daemon=True)
        suspender.start()
        result = guest.shell(f"chmod 755 {GUEST_PROGRAM} && {GUEST_PROGRAM} "
                             f"{GUEST_DIRECTORY} {options.seed} {round_index} "
                             f"{options.workers} {operations}", STRESS_SECONDS)
        suspender.join(timeout=120)
        print(result.stdout, end="")
        print(f"round {round_index}: {time.monotonic() - started:.1f} s, "
              f"exit {result.returncode}, suspends {suspends}")
        failed = any(suspends) or "failures=0" not in result.stdout.split("RESULT")[-1]
        return 1 if failed else 0
    finally:
        status = guest.power_off()
        print(f"round {round_index}: guest exit status {status}")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--emulator", type=pathlib.Path, required=True)
    parser.add_argument("--release", type=pathlib.Path, required=True)
    parser.add_argument("--source-instance", type=pathlib.Path, required=True,
                        help="a prepared instance that keeps /data on the host; "
                             "never written")
    parser.add_argument("--work-instance", type=pathlib.Path, required=True,
                        help="the instance the runner recreates and boots")
    parser.add_argument("--adb-port", type=int, default=5601)
    parser.add_argument("--vnc-port", type=int, default=5901)
    parser.add_argument("--cpus", type=int, default=4)
    parser.add_argument("--rounds", type=int, default=3,
                        help="boots, the last of which only checks")
    parser.add_argument("--workers", type=int, default=4)
    parser.add_argument("--operations", type=int, default=300)
    parser.add_argument("--suspends", type=int, default=2,
                        help="host suspends during each round's changes")
    parser.add_argument("--seed", type=int, default=20261130)
    parser.add_argument("--cxx", default="clang++",
                        help="a clang++ that targets aarch64 Linux with lld")
    options = parser.parse_args()

    recorded = json.loads((options.source_instance / "instance.json").read_text())
    release = json.loads((options.release / "release-manifest.json").read_text())
    if recorded["release_id"] != release["release_id"]:
        raise SystemExit(f"{options.source_instance} is not an instance of "
                         f"{release['release_id']}")
    clone_instance(options.source_instance, options.work_instance)
    program = build_stress(options.cxx, options.work_instance)
    failed = 0
    for round_index in range(options.rounds):
        last = round_index == options.rounds - 1
        failed += guest_round(options, program, round_index,
                              0 if last else options.operations)
        failed += host_check(options.work_instance)
    print(f"RESULT {'PASS' if not failed else 'FAIL'}")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
