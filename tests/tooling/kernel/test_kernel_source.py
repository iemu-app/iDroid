#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""kernel/common/tooling/kernel_source.py proves a line's records against its pins.

Each case builds an outer repository with a line's and a slice's source.env
and gitlinks, and a small Linux history (an upstream commit, the line's
commits, the slice's commit on them) checked out as both submodules, then
changes one thing. The repository's own records are checked last, against
every submodule that is checked out.
"""

from __future__ import annotations

__import__("sys").dont_write_bytecode = True

import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPOSITORY = Path(__file__).resolve().parents[3]
TOOL = REPOSITORY / "kernel/common/tooling/kernel_source.py"
sys.path.insert(0, str(REPOSITORY / "kernel/common/tooling"))
sys.path.insert(0, str(REPOSITORY / "scripts"))
import kernel_source  # noqa: E402
import patch_series  # noqa: E402

LINE = "kernel/mainline-6.18"
SLICE = f"{LINE}/slices/x86_64"
IDENTITY = {
    "line": f"{LINE}/source.env",
    "slice": f"{SLICE}/source.env",
}


def git(repo: Path, *arguments: str) -> str:
    return subprocess.run(
        ["git", "-C", str(repo), *arguments],
        check=True, stdin=subprocess.DEVNULL, capture_output=True, text=True,
    ).stdout.strip()


def commit(repo: Path, message: str, files: dict[str, str]) -> str:
    for relative, text in files.items():
        path = repo / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")
    git(repo, "add", "-A")
    git(repo, "commit", "-q", "-m", message)
    return git(repo, "rev-parse", "HEAD")


class Fixture:
    def __init__(self, root: Path) -> None:
        self.linux = root / "linux"
        self.linux.mkdir()
        git(self.linux, "init", "-q", ".")
        self.upstream = commit(self.linux, "Linux 6.18.99", {"Makefile": "upstream\n"})
        self.line_pin = commit(self.linux, "um: the Darwin port", {"arch/um/os-Darwin/irq.c": "irq\n"})
        self.line_pin = commit(self.linux, "um: a host call", {"arch/um/os-Darwin/host_call.c": "call\n"})
        git(self.linux, "branch", "line")
        self.slice_pin = commit(self.linux, "um: x86 tasks", {"arch/um/x86.c": "x86\n"})
        git(self.linux, "branch", "slice")
        self.outer = root / "outer"
        self.outer.mkdir()
        git(self.outer, "init", "-q", ".")
        for path, branch in ((LINE, "line"), (SLICE, "slice")):
            subprocess.run(
                ["git", "-c", "protocol.file.allow=always", "clone", "-q", "--branch", branch,
                 str(self.linux), str(self.outer / path / "linux")],
                check=True, stdin=subprocess.DEVNULL, capture_output=True)
        self.write_line()
        self.write("slice", f"UML_KERNEL_SLICE='x86_64'\nUML_KERNEL_FINAL_TREE='{self.tree(self.slice_pin)}'\n")
        git(self.outer, "add", "-A")
        git(self.outer, "commit", "-q", "-m", "pin the kernel")

    def tree(self, commit_id: str) -> str:
        return git(self.linux, "rev-parse", f"{commit_id}^{{tree}}")

    def write(self, which: str, text: str) -> None:
        path = self.outer / IDENTITY[which]
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")

    def write_line(self, **changes: str) -> None:
        count, digest = patch_series.range_provenance(self.linux, self.upstream, self.line_pin)
        values = {
            "UML_KERNEL_RELEASE_VERSION": "'6.18.99'",
            "UML_KERNEL_UPSTREAM_REPOSITORY": "'https://example.invalid/linux.git'",
            "UML_KERNEL_UPSTREAM_BRANCH": "'linux-6.18.y'",
            "UML_KERNEL_UPSTREAM_COMMIT": f"'{self.upstream}'",
            "UML_KERNEL_UPSTREAM_TREE": f"'{self.tree(self.upstream)}'",
            "UML_KERNEL_FINAL_TREE": f"'{self.tree(self.line_pin)}'",
            "UML_KERNEL_COMMIT_COUNT": str(count),
            "UML_KERNEL_COMMITS_SHA256": f"'{digest}'",
            **changes,
        }
        self.write("line", "".join(f"{key}={value}\n" for key, value in values.items()))

    def move(self, path: str, branch: str, message: str, files: dict[str, str]) -> str:
        """Commit on a branch of the Linux history and check it out in a submodule."""
        git(self.linux, "checkout", "-q", branch)
        moved = commit(self.linux, message, files)
        checkout = self.outer / path / "linux"
        git(checkout, "fetch", "-q", "origin", branch)
        git(checkout, "checkout", "-q", moved)
        git(self.outer, "add", f"{path}/linux")
        return moved

    def run(self, *arguments: str) -> subprocess.CompletedProcess:
        return subprocess.run(
            [sys.executable, "-B", str(TOOL), "--root", str(self.outer), *arguments],
            check=False, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=120)


class SourceTests(unittest.TestCase):
    def setUp(self) -> None:
        self.fixture = Fixture(Path(self.enterContext(tempfile.TemporaryDirectory())))

    def passes(self, result) -> None:
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def fails(self, result, *needles: str) -> None:
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        for needle in needles:
            self.assertIn(needle, result.stderr)

    def test_records_that_match_their_pins_pass(self) -> None:
        result = self.fixture.run("check")
        self.passes(result)
        self.assertIn(f"checked {LINE}/linux", result.stdout)
        self.assertIn(f"checked {SLICE}/linux", result.stdout)

    def test_the_commit_digest_is_the_exported_series_digest(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            series = Path(directory)
            patch_series.export_series(
                self.fixture.linux, self.fixture.upstream, self.fixture.line_pin, series)
            self.assertEqual(
                patch_series.series_provenance([series]),
                patch_series.range_provenance(
                    self.fixture.linux, self.fixture.upstream, self.fixture.line_pin))

    def test_a_slice_takes_its_line_upstream_identity(self) -> None:
        line = kernel_source.load(self.fixture.outer / IDENTITY["line"], self.fixture.outer)
        part = kernel_source.load(self.fixture.outer / IDENTITY["slice"], self.fixture.outer)
        self.assertEqual(part.relative, f"{SLICE}/linux")
        self.assertEqual(part.line.identity, line.identity)
        for key in kernel_source.UPSTREAM:
            self.assertEqual(part.values[key], line.values[key])
        self.assertNotIn(kernel_source.COUNT, part.values)

    def test_a_wrong_record_fails_and_names_it(self) -> None:
        cases = {
            "final tree": ({"UML_KERNEL_FINAL_TREE": f"'{'f' * 40}'"}, "records " + "f" * 40),
            "upstream tree": ({"UML_KERNEL_UPSTREAM_TREE": f"'{'f' * 40}'"},
                              "does not have the recorded upstream tree"),
            "commit count": ({"UML_KERNEL_COMMIT_COUNT": "7"}, "records 7 with"),
            "commit digest": ({"UML_KERNEL_COMMITS_SHA256": f"'{'0' * 64}'"}, "0" * 64),
            "upstream commit": ({"UML_KERNEL_UPSTREAM_COMMIT": f"'{'f' * 40}'"},
                                "does not have the upstream commit"),
        }
        for label, (changes, needle) in cases.items():
            with self.subTest(label):
                self.fixture.write_line(**changes)
                self.fails(self.fixture.run("check"), needle)
        self.fixture.write_line()
        self.passes(self.fixture.run("check"))

    def test_a_malformed_identity_is_refused(self) -> None:
        tree = self.fixture.tree(self.fixture.slice_pin)
        cases = {
            "restated": (f"UML_KERNEL_SLICE='x86_64'\nUML_KERNEL_FINAL_TREE='{tree}'\n"
                         f"UML_KERNEL_UPSTREAM_COMMIT='{self.fixture.upstream}'\n",
                         "a slice restates UML_KERNEL_UPSTREAM_COMMIT"),
            "other slice": (f"UML_KERNEL_SLICE='i386'\nUML_KERNEL_FINAL_TREE='{tree}'\n",
                            "names slice i386"),
            "short tree": ("UML_KERNEL_SLICE='x86_64'\nUML_KERNEL_FINAL_TREE='abc'\n",
                           "UML_KERNEL_FINAL_TREE is not a full object ID"),
        }
        for label, (text, needle) in cases.items():
            with self.subTest(label):
                self.fixture.write("slice", text)
                self.fails(self.fixture.run("check"), needle)

    def test_a_slice_that_does_not_descend_from_its_line_fails(self) -> None:
        moved = self.fixture.move(LINE, "line", "um: a later fix", {"arch/um/fix.c": "fix\n"})
        self.fixture.line_pin = moved
        self.fixture.write_line()
        self.fails(self.fixture.run("check"), f"line's pin {moved}", "rebase the slice's branch")

    def test_a_merge_in_the_pinned_history_fails(self) -> None:
        linux = self.fixture.linux
        git(linux, "checkout", "-q", "-b", "side", self.fixture.upstream)
        commit(linux, "side", {"side.c": "side\n"})
        git(linux, "checkout", "-q", "line")
        git(linux, "merge", "-q", "--no-edit", "side")
        merged = git(linux, "rev-parse", "HEAD")
        checkout = self.fixture.outer / LINE / "linux"
        git(checkout, "fetch", "-q", "origin", "line")
        git(checkout, "checkout", "-q", merged)
        git(self.fixture.outer, "add", f"{LINE}/linux")
        self.fixture.write_line(UML_KERNEL_FINAL_TREE=f"'{self.fixture.tree(merged)}'")
        self.fails(self.fixture.run("check", IDENTITY["line"]), "has a merge")

    def test_a_pin_the_checkout_lacks_fails(self) -> None:
        missing = "1" * 40
        git(self.fixture.outer, "update-index", "--cacheinfo", f"160000,{missing},{LINE}/linux")
        self.fails(self.fixture.run("check", IDENTITY["line"]), f"pins {missing}, which")

    def test_a_submodule_that_is_not_checked_out_is_skipped_unless_required(self) -> None:
        checkout = self.fixture.outer / SLICE / "linux"
        shutil.rmtree(checkout)
        checkout.mkdir()
        result = self.fixture.run("check")
        self.passes(result)
        self.assertIn(f"skipped {SLICE}/linux: not checked out", result.stdout)
        self.assertEqual(self.fixture.run("check", "--require").returncode, 1)
        self.fails(self.fixture.run("record", IDENTITY["slice"]), "is not checked out")

    def test_the_committed_pin_is_read_from_a_revision(self) -> None:
        source = kernel_source.load(self.fixture.outer / IDENTITY["line"], self.fixture.outer)
        git(self.fixture.outer, "update-index", "--cacheinfo", f"160000,{'1' * 40},{LINE}/linux")
        self.assertEqual(kernel_source.pinned_commit(source, "HEAD"), self.fixture.line_pin)
        self.assertEqual(kernel_source.pinned_commit(source), "1" * 40)
        self.assertEqual(kernel_source.problems(source, revision="HEAD"), [])

    def test_record_rewrites_the_derived_values(self) -> None:
        line_pin = self.fixture.move(LINE, "line", "um: a later fix", {"arch/um/fix.c": "fix\n"})
        git(self.fixture.linux, "checkout", "-q", "slice")
        git(self.fixture.linux, "rebase", "-q", "line")
        git(self.fixture.linux, "branch", "-f", "rebased", "slice")
        checkout = self.fixture.outer / SLICE / "linux"
        git(checkout, "fetch", "-q", "origin", "+slice:refs/remotes/origin/slice")
        slice_pin = git(self.fixture.linux, "rev-parse", "slice")
        git(checkout, "checkout", "-q", slice_pin)
        git(self.fixture.outer, "add", f"{SLICE}/linux")
        self.fails(self.fixture.run("check"), "records")
        recorded = self.fixture.run("record")
        self.passes(recorded)
        self.assertIn(f"UML_KERNEL_FINAL_TREE={self.fixture.tree(line_pin)}", recorded.stdout)
        self.assertIn("UML_KERNEL_COMMIT_COUNT=3", recorded.stdout)
        self.assertIn(f"UML_KERNEL_FINAL_TREE={self.fixture.tree(slice_pin)}", recorded.stdout)
        self.passes(self.fixture.run("check"))
        text = (self.fixture.outer / IDENTITY["line"]).read_text(encoding="utf-8")
        self.assertIn(f"UML_KERNEL_UPSTREAM_COMMIT='{self.fixture.upstream}'", text)


class RepositoryTests(unittest.TestCase):
    def test_the_repository_records_match_every_checked_out_submodule(self) -> None:
        sources = kernel_source.discover(REPOSITORY)
        self.assertEqual(
            [source.relative for source in sources],
            [f"{LINE}/linux", f"{SLICE}/linux"])
        for source in sources:
            with self.subTest(source.relative):
                # The pin is in the index whether or not it is checked out.
                kernel_source.pinned_commit(source)
                if not source.checked_out():
                    continue
                self.assertEqual(kernel_source.problems(source), [])


if __name__ == "__main__":
    unittest.main(verbosity=2)
