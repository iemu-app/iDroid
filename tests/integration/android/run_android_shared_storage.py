#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""What the host changes in an Android guest's shared storage shows in Android, through /sdcard and beneath it.

The guest's shared storage can be a folder of the host's that darwinfs shares over /data/media/0, which /sdcard
shows through MediaProvider's FUSE daemon (android/lineage-24/README.md, "Shared storage on the host"). The runner
changes files in that folder on the host, the ways the host's applications do, and reads each file in the guest after
each change: as the shell user through /sdcard (FUSE, with passthrough where the kernel offers it) and, where the build
has `su`, as root through /data/media/0 (darwinfs). Every read must show the host's change within the deadline
(--deadline). The changes, to the files of a new folder under Download:

- ``new``: a file made on the host;
- ``delete``: that file deleted;
- ``in-place``: a second file rewritten in place, to another size;
- ``same-size``: rewritten in place to the same size, with its modification time put back;
- ``replace``, ``replace-again``: a new file renamed over it, as the Files app and many applications save;
- ``in-place-after-replace``: the file that replaced it rewritten in place;
- ``replace-while-open``: replaced while a guest process holds the file open;
- ``recreate``: deleted and made again at once.

The file is read before each change, so the daemon has a node for its name and, with passthrough, a backing file for
the node, and every read opens the file anew.

The guest is a running one, named by --serial, whose shared storage is --host-folder or the folder of an Andarium
guest in the iOS Simulator (--simulator, with --instance for a harness launch's instance), or the release on fresh
data started with the macOS launcher (tools/boot_android.py --host-media) on a folder of its own. The runner prints
one line per check, keeps going after a failed check, and fails when any check fails.

usage: run_android_shared_storage.py --serial HOST:PORT (--host-folder DIR | --simulator DEVICE [--instance NAME])
                                     [--deadline SECONDS] [--no-root]
       run_android_shared_storage.py [--release DIR] [--emulator PATH] [--deadline SECONDS]
"""

from __future__ import annotations

# Standalone runners must not leave source-adjacent bytecode caches.
__import__("sys").dont_write_bytecode = True

import argparse
import os
import pathlib
import secrets
import select
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from dataclasses import dataclass
from typing import Callable, Protocol, Sequence

REPOSITORY = pathlib.Path(__file__).resolve().parents[3]
LAUNCHER = REPOSITORY / "tools" / "boot_android.py"
sys.path.insert(0, str(REPOSITORY / "tests" / "integration" / "support"))
import andarium  # noqa: E402
import slot_ports  # noqa: E402

DEFAULT_ADB_PORT = 5575
# darwinfs trusts names and attributes for a second and takes the host's reports of what it changed at once.
DEFAULT_DEADLINE = 2.0
POLL_SECONDS = 0.1
# How long the run's folder may take to show in the guest, and the guest's /sdcard to come up after a boot.
SETUP_SECONDS = 60
# KernelSU's su can answer some seconds after the boot completes; a build without su waits this long once.
ROOT_SECONDS = 30
# The longest a guest process holds a file open for replace-while-open.
HOLD_SECONDS = 60
GUEST_ROOT = "/sdcard"
LOWER_ROOT = "/data/media/0"
PARENT = "Download"
STATUS_MARK = "@@shared-storage-status="
TERMINATION_SIGNALS = (signal.SIGTERM, signal.SIGINT, signal.SIGHUP)


class Failure(RuntimeError):
    pass


@dataclass(frozen=True)
class Read:
    """One cat of a file in the guest: its exit status and what it printed (the content, or the error)."""

    status: int
    text: str

    def shows(self, expected: str | None) -> bool:
        """Whether the read shows the file as expected: this content, or (None) no file."""
        if expected is None:
            return self.status != 0 and "No such file" in self.text
        return self.status == 0 and self.text == expected

    def describe(self) -> str:
        if self.status != 0:
            return f"error {self.status}: {self.text.strip()}"
        return repr(self.text)


def read_command(relative: str, as_root: bool) -> str:
    """The guest shell command that reads a file of shared storage through each layer, in order."""

    def cat(path: str) -> str:
        return f"cat {shlex.quote(path)} 2>&1; status=$?; echo; echo {STATUS_MARK}$status"

    command = cat(f"{GUEST_ROOT}/{relative}")
    if as_root:
        command += "; su -c " + shlex.quote(cat(f"{LOWER_ROOT}/{relative}"))
    return command


def parse_reads(output: str) -> list[Read]:
    """The reads of read_command's output, in order."""
    reads: list[Read] = []
    rest = output
    while True:
        at = rest.find("\n" + STATUS_MARK)
        if at < 0:
            return reads
        end = rest.find("\n", at + 1)
        status = rest[at + 1 + len(STATUS_MARK):end if end >= 0 else len(rest)].strip()
        if not status.lstrip("-").isdigit():
            raise Failure(f"a read ended in {status!r}, not an exit status")
        reads.append(Read(int(status), rest[:at]))
        rest = rest[end + 1:] if end >= 0 else ""


class Holder(Protocol):
    def release(self) -> None: ...


class Guest(Protocol):
    """What the checks need of a guest: its layers' names, a read through each, and a process holding a file open."""

    layers: Sequence[str]

    def read(self, relative: str) -> list[Read]: ...

    def hold(self, relative: str) -> Holder: ...


class Device:
    def __init__(self, adb: str, serial: str) -> None:
        self.adb, self.serial = adb, serial

    def run(self, *arguments: str, timeout: int = 30) -> subprocess.CompletedProcess:
        return subprocess.run([self.adb, *arguments], text=True, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, timeout=timeout, check=False)

    def connect(self) -> bool:
        try:
            if ":" in self.serial:
                self.run("connect", self.serial, timeout=15)
            state = self.run("-s", self.serial, "get-state", timeout=15)
        except subprocess.TimeoutExpired:
            return False
        return state.returncode == 0 and state.stdout.strip() == "device"

    def shell(self, command: str, timeout: int = 30) -> subprocess.CompletedProcess:
        return self.run("-s", self.serial, "shell", command, timeout=timeout)


class AdbHolder:
    """A guest process (adb shell) that holds a file of shared storage open until released, at most HOLD_SECONDS."""

    def __init__(self, device: Device, relative: str) -> None:
        path = shlex.quote(f"{GUEST_ROOT}/{relative}")
        self.process = subprocess.Popen(
            [device.adb, "-s", device.serial, "shell", f"exec 3< {path} && echo held && exec sleep {HOLD_SECONDS}"],
            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        assert self.process.stdout is not None
        ready, _, _ = select.select([self.process.stdout], [], [], 30)
        line = self.process.stdout.readline().decode(errors="replace").strip() if ready else ""
        if line != "held":
            self.release()
            raise Failure(f"no guest process could hold {relative} open: {line or 'no answer within 30 s'}")

    def release(self) -> None:
        if self.process.poll() is None:
            self.process.terminate()
            try:
                self.process.wait(timeout=15)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait(timeout=15)


class AdbGuest:
    def __init__(self, device: Device, as_root: bool) -> None:
        self.device, self.as_root = device, as_root
        self.layers = ("FUSE", "darwinfs") if as_root else ("FUSE",)

    def read(self, relative: str) -> list[Read]:
        result = self.device.shell(read_command(relative, self.as_root))
        reads = parse_reads(result.stdout)
        if len(reads) != len(self.layers):
            raise Failure(f"reading {relative} gave {len(reads)} reads, not {len(self.layers)}: "
                          f"{(result.stdout + result.stderr).strip()[:300]!r}")
        return reads

    def hold(self, relative: str) -> Holder:
        return AdbHolder(self.device, relative)


class HostFolder:
    """The run's folder in the host's side of the guest's shared storage, changed the ways host applications do."""

    def __init__(self, storage: pathlib.Path, name: str) -> None:
        self.relative = f"{PARENT}/{name}"
        self.path = storage / PARENT / name

    def create(self) -> None:
        self.path.mkdir(parents=True)

    def remove(self) -> None:
        shutil.rmtree(self.path, ignore_errors=True)

    def file(self, name: str) -> pathlib.Path:
        return self.path / name

    def write_new(self, name: str, text: str) -> None:
        with open(self.file(name), "xb") as stream:
            stream.write(text.encode())

    def rewrite(self, name: str, text: str) -> None:
        """Rewrite in place: the same file, truncated and written."""
        descriptor = os.open(self.file(name), os.O_WRONLY | os.O_TRUNC)
        try:
            os.write(descriptor, text.encode())
        finally:
            os.close(descriptor)

    def rewrite_same_size(self, name: str, text: str) -> None:
        """Rewrite in place to the same size and put the modification time back."""
        before = os.stat(self.file(name))
        if before.st_size != len(text.encode()):
            raise Failure(f"{name}: a same-size rewrite of {before.st_size} bytes was given {len(text)}")
        descriptor = os.open(self.file(name), os.O_WRONLY)
        try:
            os.write(descriptor, text.encode())
        finally:
            os.close(descriptor)
        os.utime(self.file(name), ns=(before.st_atime_ns, before.st_mtime_ns))

    def replace(self, name: str, text: str) -> None:
        """Write a new file beside it and rename it over the file."""
        staged = self.file(name + ".new")
        with open(staged, "xb") as stream:
            stream.write(text.encode())
        os.replace(staged, self.file(name))

    def delete(self, name: str) -> None:
        os.unlink(self.file(name))

    def recreate(self, name: str, text: str) -> None:
        """Delete the file and make it again at once."""
        self.delete(name)
        self.write_new(name, text)


@dataclass
class Outcome:
    name: str
    seconds: list[float | None]
    last: list[Read]

    @property
    def passed(self) -> bool:
        return all(seconds is not None for seconds in self.seconds)


def wait_for(guest: Guest, relative: str, expected: str | None, deadline: float,
             clock: Callable[[], float] = time.monotonic) -> tuple[list[float | None], list[Read]]:
    """Read the file through every layer until each has shown it as expected once, or the deadline passes.

    Returns the seconds each layer took (None: not within the deadline) and its last read.
    """
    started = clock()
    seconds: list[float | None] = [None] * len(guest.layers)
    last: list[Read] = []
    while True:
        last = guest.read(relative)
        elapsed = clock() - started
        for index, read in enumerate(last):
            if seconds[index] is None and read.shows(expected):
                seconds[index] = elapsed
        if all(value is not None for value in seconds) or elapsed >= deadline:
            return seconds, last
        time.sleep(POLL_SECONDS)


def report(outcome: Outcome, layers: Sequence[str], expected: str | None, deadline: float) -> str:
    parts = []
    for layer, seconds, read in zip(layers, outcome.seconds, outcome.last):
        if seconds is not None:
            parts.append(f"{layer} {seconds:.2f} s")
        else:
            wanted = "no file" if expected is None else repr(expected)
            parts.append(f"{layer} still {read.describe()} after {deadline:.1f} s, not {wanted}")
    return f"{'ok' if outcome.passed else 'FAIL'} {outcome.name}: " + ", ".join(parts)


def run_checks(guest: Guest, folder: HostFolder, deadline: float, nonce: str,
               emit: Callable[[str], None] = print) -> list[Outcome]:
    """Change the folder's files on the host and check each change in the guest. Returns every check's outcome."""
    outcomes: list[Outcome] = []

    def check(name: str, file: str, expected: str | None, change: Callable[[], None]) -> None:
        change()
        seconds, last = wait_for(guest, f"{folder.relative}/{file}", expected, deadline)
        outcome = Outcome(name, seconds, last)
        outcomes.append(outcome)
        emit(report(outcome, guest.layers, expected, deadline))

    def text(step: int) -> str:
        # Every step's content has the same length, which the same-size rewrite needs.
        return f"step-{step}-{nonce}"

    check("new", "a.txt", text(1), lambda: folder.write_new("a.txt", text(1)))
    check("delete", "a.txt", None, lambda: folder.delete("a.txt"))
    # The file the remaining checks change, read once first so the daemon has a node for it.
    check("new (b.txt)", "b.txt", text(2) + "-first", lambda: folder.write_new("b.txt", text(2) + "-first"))
    check("in-place", "b.txt", text(3), lambda: folder.rewrite("b.txt", text(3)))
    check("same-size", "b.txt", text(4), lambda: folder.rewrite_same_size("b.txt", text(4)))
    check("replace", "b.txt", text(5), lambda: folder.replace("b.txt", text(5)))
    check("replace-again", "b.txt", text(6), lambda: folder.replace("b.txt", text(6)))
    check("in-place-after-replace", "b.txt", text(7) + "-longer",
          lambda: folder.rewrite("b.txt", text(7) + "-longer"))
    holder = guest.hold(f"{folder.relative}/b.txt")
    try:
        check("replace-while-open", "b.txt", text(8), lambda: folder.replace("b.txt", text(8)))
    finally:
        holder.release()
    check("recreate", "b.txt", text(9), lambda: folder.recreate("b.txt", text(9)))
    return outcomes


def simulator_storage(device: str, bundle: str, instance: str | None) -> pathlib.Path:
    """The host folder of an Andarium guest's shared storage in the iOS Simulator."""
    result = subprocess.run(["xcrun", "simctl", "get_app_container", device, bundle, "data"], text=True,
                            stdin=subprocess.DEVNULL, capture_output=True, timeout=60, check=False)
    if result.returncode != 0:
        raise Failure(f"no data container of {bundle} on {device}: {result.stderr.strip()}")
    container = pathlib.Path(result.stdout.strip())
    # AppEntry.sharedStorageDirectory: an instance's folder beside its guest, or the application's Documents.
    if instance:
        return container / "Library" / "TestGuests" / instance / "Shared storage"
    return container / "Documents"


def has_root(device: Device, seconds: float = ROOT_SECONDS) -> bool:
    """Whether su gives the shell root, asked until it does or for ``seconds``."""
    deadline = time.monotonic() + seconds
    while True:
        try:
            result = device.shell("su -c id", timeout=20)
            if result.returncode == 0 and "uid=0(" in result.stdout:
                return True
        except subprocess.TimeoutExpired:
            pass
        if time.monotonic() >= deadline:
            return False
        time.sleep(2)


def wait_booted(device: Device, seconds: int, guest: subprocess.Popen | None) -> None:
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        if guest is not None and guest.poll() is not None:
            raise Failure(f"the guest's launcher exited ({guest.returncode}) before the guest booted")
        try:
            if device.connect():
                booted = device.shell("getprop sys.boot_completed", timeout=15).stdout.strip() == "1"
                if booted and device.shell(f"ls {GUEST_ROOT}/", timeout=15).returncode == 0:
                    return
        except subprocess.TimeoutExpired:
            pass
        time.sleep(2)
    raise Failure(f"the guest was not booted with {GUEST_ROOT} up within {seconds} s")


def check_guest(device: Device, storage: pathlib.Path, options: argparse.Namespace) -> bool:
    if not storage.is_dir():
        raise Failure(f"the shared storage folder {storage} does not exist")
    as_root = not options.no_root and has_root(device)
    guest = AdbGuest(device, as_root)
    fingerprint = device.shell("getprop ro.build.fingerprint").stdout.strip()
    print(f"guest: {fingerprint}; reads through {' and '.join(guest.layers)}"
          + ("" if as_root else " (no su: darwinfs not read)"))
    nonce = secrets.token_hex(4)
    folder = HostFolder(storage, f"shared-storage-check-{nonce}")
    folder.create()
    try:
        # The folder showing in the guest is what ties the host folder to the guest's shared storage.
        folder.write_new("ready.txt", nonce)
        seconds, last = wait_for(guest, f"{folder.relative}/ready.txt", nonce, SETUP_SECONDS)
        if seconds[0] is None:
            raise Failure(f"{GUEST_ROOT}/{folder.relative} does not show the host's {folder.path} "
                          f"within {SETUP_SECONDS} s: {last[0].describe()}")
        outcomes = run_checks(guest, folder, options.deadline, nonce)
    finally:
        folder.remove()
    failed = [outcome.name for outcome in outcomes if not outcome.passed]
    if failed:
        print(f"FAIL: {len(failed)} of {len(outcomes)} checks: {', '.join(failed)}", file=sys.stderr)
        return False
    print("PASS")
    return True


def stop_launcher(guest: subprocess.Popen) -> None:
    if guest.poll() is None:
        guest.send_signal(signal.SIGTERM)
        try:
            guest.wait(timeout=120)
        except subprocess.TimeoutExpired:
            guest.kill()
            guest.wait(timeout=30)


def terminate_on_signal(signum: int, _frame: object) -> None:
    for name in TERMINATION_SIGNALS:
        signal.signal(name, signal.SIG_IGN)
    raise SystemExit(128 + signum)


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--serial", help="a running guest (host:port); no guest is launched")
    parser.add_argument("--host-folder", type=pathlib.Path,
                        help="the host folder of the running guest's shared storage")
    parser.add_argument("--simulator", help="the iOS Simulator (name or identifier) that runs the guest under Andarium")
    parser.add_argument("--instance", help="the Andarium guest instance (ANDARIUM_GUEST_INSTANCE) of --simulator")
    parser.add_argument("--bundle-id", default=andarium.BUNDLE_ID,
                        help=f"Andarium's bundle ID in --simulator (default: {andarium.BUNDLE_ID})")
    parser.add_argument("--deadline", type=float, default=DEFAULT_DEADLINE,
                        help=f"seconds each layer has to show a change (default: {DEFAULT_DEADLINE})")
    parser.add_argument("--no-root", action="store_true", help="read through /sdcard only, even where su works")
    parser.add_argument("--adb", default="adb")
    parser.add_argument("--release", type=pathlib.Path, help="release directory (default: the accepted release)")
    parser.add_argument("--emulator", type=pathlib.Path, help="the Android macOS executable (the launcher's default)")
    parser.add_argument("--adb-port", type=int, default=slot_ports.slot_port(slot_ports.ADB_OFFSET, DEFAULT_ADB_PORT),
                        help="loopback port the launcher forwards adbd to (default: the guest slot's first port)")
    parser.add_argument("--cpus", type=int, default=4)
    parser.add_argument("--boot-timeout", type=int, default=900)
    return parser


def option_problem(options: argparse.Namespace) -> str | None:
    """Why the options name no guest and folder, or None."""
    if options.serial and not (options.host_folder or options.simulator):
        return "--serial needs --host-folder or --simulator"
    if options.host_folder and options.simulator:
        return "--host-folder and --simulator both name the folder"
    if not options.serial and (options.host_folder or options.simulator or options.instance):
        return "--host-folder, --simulator and --instance name the folder of a running guest given by --serial"
    return None


def main() -> int:
    # One line per check, in order with the failures on stderr, also when the output is a log.
    sys.stdout.reconfigure(line_buffering=True)
    parser = build_parser()
    options = parser.parse_args()
    problem = option_problem(options)
    if problem:
        parser.error(problem)

    adb = shutil.which(options.adb) or options.adb
    launcher: subprocess.Popen | None = None
    for name in TERMINATION_SIGNALS:
        signal.signal(name, terminate_on_signal)
    with tempfile.TemporaryDirectory(prefix="android-shared-storage-") as scratch_name:
        scratch = pathlib.Path(scratch_name)
        serial = options.serial or f"127.0.0.1:{options.adb_port}"
        log_path = scratch / "launcher.log"
        try:
            if options.serial:
                storage = options.host_folder or simulator_storage(options.simulator, options.bundle_id,
                                                                   options.instance)
            else:
                storage = scratch / "shared-storage"
                storage.mkdir()
                launch = [sys.executable, str(LAUNCHER), "--instance", str(scratch / "instance"),
                          "--host-media", str(storage), "--adb", adb, "--adb-port", str(options.adb_port),
                          "--display", "offscreen", "--cpus", str(options.cpus),
                          "--boot-timeout", str(options.boot_timeout)]
                if options.release:
                    launch += ["--release", str(options.release)]
                if options.emulator:
                    launch += ["--emulator", str(options.emulator)]
                with open(log_path, "wb") as log:
                    launcher = subprocess.Popen(launch, stdin=subprocess.DEVNULL, stdout=log,
                                                stderr=subprocess.STDOUT,
                                                env={**os.environ, "PYTHONDONTWRITEBYTECODE": "1"})
            device = Device(adb, serial)
            wait_booted(device, options.boot_timeout if launcher else SETUP_SECONDS, launcher)
            print(f"shared storage on the host: {storage}")
            return 0 if check_guest(device, storage, options) else 1
        except (Failure, subprocess.TimeoutExpired, OSError) as problem:
            print(f"FAIL: {problem}", file=sys.stderr)
            if log_path.is_file():
                print("launcher log tail:\n" + "\n".join(log_path.read_text(errors="replace").splitlines()[-30:]),
                      file=sys.stderr)
            return 1
        finally:
            for name in TERMINATION_SIGNALS:
                signal.signal(name, signal.SIG_IGN)
            if launcher is not None:
                stop_launcher(launcher)
                subprocess.run([adb, "disconnect", serial], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                               stderr=subprocess.DEVNULL, timeout=30, check=False)


if __name__ == "__main__":
    raise SystemExit(main())
