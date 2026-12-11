#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""The shared storage runner without a guest: its reads, its host changes, and its verdict on layers that cache.

run_android_shared_storage.py changes files in a guest's shared storage folder on the host and reads them in the
guest through /sdcard (FUSE) and /data/media/0 (darwinfs). Here its guest shell command runs on the host's shell with
both roots swapped for directories and a stub `su`; its host changes run on a temporary folder; and its checks run
against fake layers: one that reads the folder, one that keeps a node per name with the file it first opened, as
MediaProvider's daemon kept a passthrough backing file before route p0019 gave a replaced name a node of its own, and
one that does what the daemon does now.
"""

from __future__ import annotations

__import__("sys").dont_write_bytecode = True

import importlib.util
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[2] / "integration/android/run_android_shared_storage.py"
SPEC = importlib.util.spec_from_file_location("run_android_shared_storage", SCRIPT)
assert SPEC is not None and SPEC.loader is not None
runner = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = runner
SPEC.loader.exec_module(runner)

STUB_SU = """#!/bin/sh
[ "$1" = -c ] || exit 64
exec /bin/sh -c "$2"
"""

STALE_CHECKS = ["replace", "replace-again", "in-place-after-replace", "replace-while-open", "recreate"]


class NoHolder:
    def release(self) -> None:
        pass


class Layer:
    """A layer that reads the host folder's file anew each time (darwinfs)."""

    def __init__(self, storage: Path) -> None:
        self.storage = storage

    def read(self, relative: str) -> "runner.Read":
        try:
            return runner.Read(0, (self.storage / relative).read_text())
        except FileNotFoundError:
            return runner.Read(1, f"cat: {relative}: No such file or directory\n")

    def close(self) -> None:
        pass


class NodeLayer(Layer):
    """A FUSE layer with a node per name that keeps the file it first opened until a lookup finds no file.

    With ``follow_replacement``, a lookup that finds another file under the name gives it a new node, as route p0019's
    daemon does; without it, the node passes through to the file it first opened, as before.
    """

    def __init__(self, storage: Path, follow_replacement: bool) -> None:
        super().__init__(storage)
        self.follow_replacement = follow_replacement
        self.nodes: dict[str, tuple[int, int]] = {}

    def forget(self, relative: str) -> None:
        if relative in self.nodes:
            os.close(self.nodes.pop(relative)[0])

    def read(self, relative: str) -> "runner.Read":
        path = self.storage / relative
        try:
            inode = os.lstat(path).st_ino
        except FileNotFoundError:
            self.forget(relative)
            return super().read(relative)
        if relative in self.nodes and self.follow_replacement and self.nodes[relative][1] != inode:
            self.forget(relative)
        if relative not in self.nodes:
            self.nodes[relative] = (os.open(path, os.O_RDONLY), inode)
        descriptor = self.nodes[relative][0]
        return runner.Read(0, os.pread(descriptor, 1 << 16, 0).decode())

    def close(self) -> None:
        for relative in list(self.nodes):
            self.forget(relative)


class FakeGuest:
    def __init__(self, fuse: Layer, lower: Layer) -> None:
        self.layers = ("FUSE", "darwinfs")
        self.fuse, self.lower = fuse, lower

    def read(self, relative: str) -> list["runner.Read"]:
        return [self.fuse.read(relative), self.lower.read(relative)]

    def hold(self, relative: str) -> NoHolder:
        return NoHolder()


class SharedStorageRunnerTests(unittest.TestCase):
    def setUp(self) -> None:
        directory = tempfile.TemporaryDirectory(prefix="shared-storage-runner-")
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.storage = self.root / "storage"
        (self.storage / runner.PARENT).mkdir(parents=True)
        poll = runner.POLL_SECONDS
        runner.POLL_SECONDS = 0.01
        self.addCleanup(setattr, runner, "POLL_SECONDS", poll)

    def run_checks(self, fuse: Layer) -> tuple[list["runner.Outcome"], list[str]]:
        lower = Layer(self.storage)
        guest = FakeGuest(fuse, lower)
        folder = runner.HostFolder(self.storage, "check")
        folder.create()
        lines: list[str] = []
        try:
            outcomes = runner.run_checks(guest, folder, 0.2, "0123abcd", emit=lines.append)
        finally:
            fuse.close()
        return outcomes, lines

    def test_the_read_command_reads_each_layer_in_a_shell(self) -> None:
        sdcard, lower, bin_directory = self.root / "sdcard", self.root / "lower", self.root / "bin"
        for directory in (sdcard, lower, bin_directory):
            directory.mkdir()
        (sdcard / "it's here.txt").write_text("through fuse\nsecond line")
        (lower / "it's here.txt").write_text("")
        stub = bin_directory / "su"
        stub.write_text(STUB_SU)
        stub.chmod(0o755)

        def run(relative: str, as_root: bool) -> list["runner.Read"]:
            command = runner.read_command(relative, as_root).replace(
                runner.GUEST_ROOT + "/", f"{sdcard}/").replace(runner.LOWER_ROOT + "/", f"{lower}/")
            result = subprocess.run(["/bin/sh", "-c", command], env={"PATH": f"{bin_directory}:/usr/bin:/bin"},
                                    stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=30, check=False)
            return runner.parse_reads(result.stdout)

        both = run("it's here.txt", True)
        self.assertEqual(len(both), 2)
        self.assertTrue(both[0].shows("through fuse\nsecond line"))
        self.assertTrue(both[1].shows(""))
        missing = run("gone.txt", True)
        self.assertTrue(all(read.shows(None) for read in missing))
        self.assertFalse(missing[0].shows(""))
        self.assertEqual(len(run("it's here.txt", False)), 1)
        with self.assertRaises(runner.Failure):
            runner.parse_reads(f"text\n{runner.STATUS_MARK}x\n")

    def test_the_host_changes_keep_or_replace_the_file_as_named(self) -> None:
        folder = runner.HostFolder(self.storage, "changes")
        folder.create()
        self.assertEqual(folder.relative, f"{runner.PARENT}/changes")
        folder.write_new("f", "0123456789")
        first = os.stat(folder.file("f"))
        folder.rewrite("f", "abc")
        self.assertEqual(os.stat(folder.file("f")).st_ino, first.st_ino)
        self.assertEqual(folder.file("f").read_text(), "abc")
        os.utime(folder.file("f"), ns=(first.st_atime_ns, first.st_mtime_ns - 5_000_000_000))
        before = os.stat(folder.file("f"))
        folder.rewrite_same_size("f", "xyz")
        after = os.stat(folder.file("f"))
        self.assertEqual((after.st_ino, after.st_size, after.st_mtime_ns), (before.st_ino, 3, before.st_mtime_ns))
        self.assertEqual(folder.file("f").read_text(), "xyz")
        with self.assertRaises(runner.Failure):
            folder.rewrite_same_size("f", "longer")
        folder.replace("f", "replaced")
        self.assertNotEqual(os.stat(folder.file("f")).st_ino, after.st_ino)
        self.assertEqual(sorted(path.name for path in folder.path.iterdir()), ["f"])
        folder.recreate("f", "again")
        self.assertEqual(folder.file("f").read_text(), "again")
        folder.delete("f")
        self.assertFalse(folder.file("f").exists())
        folder.remove()
        self.assertFalse(folder.path.exists())

    def test_layers_that_read_the_folder_pass_every_check(self) -> None:
        outcomes, lines = self.run_checks(Layer(self.storage))
        self.assertTrue(all(outcome.passed for outcome in outcomes), lines)
        self.assertEqual(len(outcomes), 10)
        self.assertTrue(all(line.startswith("ok ") for line in lines))

    def test_a_node_kept_with_the_file_it_first_opened_fails_every_replacement(self) -> None:
        outcomes, lines = self.run_checks(NodeLayer(self.storage, follow_replacement=False))
        self.assertEqual([outcome.name for outcome in outcomes if not outcome.passed], STALE_CHECKS, lines)
        for outcome in outcomes:
            # darwinfs, read anew, shows every change; only the FUSE layer serves the old file.
            self.assertIsNotNone(outcome.seconds[1])
        failed = next(line for line in lines if line.startswith("FAIL replace:"))
        self.assertIn("FUSE still 'step-4-0123abcd' after 0.2 s, not 'step-5-0123abcd'", failed)
        self.assertRegex(failed, r"darwinfs [0-9.]+ s")

    def test_a_node_given_anew_to_a_replaced_name_passes_every_check(self) -> None:
        outcomes, lines = self.run_checks(NodeLayer(self.storage, follow_replacement=True))
        self.assertTrue(all(outcome.passed for outcome in outcomes), lines)

    def test_a_folder_is_named_for_a_running_guest_only(self) -> None:
        parser = runner.build_parser()

        def problem(*arguments: str) -> str | None:
            return runner.option_problem(parser.parse_args(list(arguments)))

        self.assertIsNone(problem("--serial", "127.0.0.1:5555", "--simulator", "booted", "--instance", "x"))
        self.assertIsNone(problem("--serial", "127.0.0.1:5555", "--host-folder", "/storage"))
        self.assertIsNone(problem("--release", "/release"))
        self.assertIsNotNone(problem("--serial", "127.0.0.1:5555"))
        self.assertIsNotNone(problem("--host-folder", "/storage"))
        self.assertIsNotNone(problem("--serial", "127.0.0.1:5555", "--host-folder", "/s", "--simulator", "booted"))


if __name__ == "__main__":
    unittest.main()
