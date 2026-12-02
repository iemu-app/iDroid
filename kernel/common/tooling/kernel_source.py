#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Read, check and record the source identity of the maintained kernel lines.

A line, and each slice of it, is built from a submodule of the iemu-linux
repository: ``linux`` beside its ``source.env``. The outer repository pins the
submodule's commit (its gitlink); ``source.env`` records what cannot be read
without the submodule:

- ``UML_KERNEL_FINAL_TREE``: the pinned commit's tree, which a kernel artifact
  records as its final tree;
- a line's ``UML_KERNEL_UPSTREAM_*`` values: the stable release commit the
  pinned history starts from, and its tree;
- a line's ``UML_KERNEL_COMMIT_COUNT`` and ``UML_KERNEL_COMMITS_SHA256``: the
  commits from that release to the pin and the SHA-256 over their stable patch
  exports (``scripts/patch_series.py``), which an Android release records.

A slice's ``source.env`` names its slice (its directory) and takes its line's
upstream identity from the line's ``source.env`` two directories up; its pin
descends from the line's.

``check`` proves every record against each submodule that is checked out, and
``record`` rewrites the derived values (tree, count and digest) from the
pinned commits, which must be checked out.
"""

from __future__ import annotations

import argparse
import re
import subprocess
import sys
from dataclasses import dataclass
from pathlib import Path

sys.dont_write_bytecode = True
ROOT = Path(__file__).resolve().parents[3]
for _tools in ("kernel/common/artifacts", "scripts"):
    if str(ROOT / _tools) not in sys.path:
        sys.path.insert(0, str(ROOT / _tools))

from contract_checks import parse_assignments, replace_assignment  # noqa: E402

IDENTITY = "source.env"
SUBMODULE = "linux"
FINAL_TREE = "UML_KERNEL_FINAL_TREE"
SLICE = "UML_KERNEL_SLICE"
UPSTREAM = (
    "UML_KERNEL_RELEASE_VERSION",
    "UML_KERNEL_UPSTREAM_REPOSITORY",
    "UML_KERNEL_UPSTREAM_BRANCH",
    "UML_KERNEL_UPSTREAM_COMMIT",
    "UML_KERNEL_UPSTREAM_TREE",
)
COUNT = "UML_KERNEL_COMMIT_COUNT"
DIGEST = "UML_KERNEL_COMMITS_SHA256"
OBJECT_ID = re.compile(r"^[0-9a-f]{40}$")
SHA256 = re.compile(r"^[0-9a-f]{64}$")
GITLINK = "160000"


class SourceError(Exception):
    pass


@dataclass(frozen=True)
class Source:
    """One line's or slice's identity file and the submodule beside it."""

    root: Path
    identity: Path
    values: dict[str, str]
    line: Source | None

    @property
    def path(self) -> Path:
        return self.identity.parent / SUBMODULE

    @property
    def relative(self) -> str:
        """The submodule's path in the outer repository."""
        try:
            return self.path.relative_to(self.root).as_posix()
        except ValueError:
            raise SourceError(f"{self.identity} is outside {self.root}") from None

    @property
    def name(self) -> str:
        try:
            return self.identity.relative_to(self.root).as_posix()
        except ValueError:
            return str(self.identity)

    @property
    def final_tree(self) -> str:
        return self.values[FINAL_TREE]

    def checked_out(self) -> bool:
        # An uninitialized submodule is an empty directory; Git run there
        # would answer for the outer repository.
        return (self.path / ".git").exists()


def load(identity: Path, root: Path = ROOT) -> Source:
    """Read one identity file; a slice's takes its line's upstream identity."""
    root = root.absolute()
    identity = identity if identity.is_absolute() else root / identity
    own = parse_assignments(identity, SourceError)
    line = None
    if SLICE in own:
        if own[SLICE] != identity.parent.name:
            raise SourceError(f"{identity}: names slice {own[SLICE]}, not its directory's")
        restated = [key for key in (*UPSTREAM, COUNT, DIGEST) if key in own]
        if restated:
            raise SourceError(f"{identity}: a slice restates {', '.join(restated)}")
        line = load(identity.parents[2] / IDENTITY, root)
        if line.line is not None:
            raise SourceError(f"{identity}: {line.identity} is a slice itself")
        values = {**{key: line.values[key] for key in UPSTREAM}, **own}
        required: tuple[str, ...] = (FINAL_TREE,)
    else:
        values = dict(own)
        required = (*UPSTREAM, FINAL_TREE, COUNT, DIGEST)
    for key in required:
        if not values.get(key):
            raise SourceError(f"{identity}: {key} is not set")
    for key in (FINAL_TREE, "UML_KERNEL_UPSTREAM_COMMIT", "UML_KERNEL_UPSTREAM_TREE"):
        if not OBJECT_ID.fullmatch(values[key]):
            raise SourceError(f"{identity}: {key} is not a full object ID")
    if line is None:
        if not values[COUNT].isdigit() or int(values[COUNT]) < 1:
            raise SourceError(f"{identity}: {COUNT} is not a positive count")
        if not SHA256.fullmatch(values[DIGEST]):
            raise SourceError(f"{identity}: {DIGEST} is not a SHA-256")
    return Source(root, identity, values, line)


def discover(root: Path = ROOT) -> list[Source]:
    """Every line's and slice's identity, each line before its slices."""
    root = root.absolute()
    paths = sorted(root.glob(f"kernel/*/{IDENTITY}"))
    paths += sorted(root.glob(f"kernel/*/slices/*/{IDENTITY}"))
    return [load(path, root) for path in paths]


def git(repository: Path, *arguments: str, check: bool = True) -> str:
    result = subprocess.run(
        ["git", "-C", str(repository), *arguments],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        stdin=subprocess.DEVNULL,
        check=False,
    )
    if check and result.returncode != 0:
        detail = result.stderr.decode(errors="replace").strip()
        raise SourceError(f"git {' '.join(arguments)} failed in {repository}: {detail}")
    return result.stdout.decode(errors="replace")


def pinned_commit(source: Source, revision: str | None = None) -> str:
    """The commit the outer repository pins: its index's, or a revision's."""
    if revision is None:
        fields = git(source.root, "ls-files", "--stage", "--", source.relative).split()
        mode, commit = (fields[0], fields[1]) if len(fields) >= 4 else ("", "")
    else:
        fields = git(source.root, "ls-tree", revision, "--", source.relative).split()
        mode, commit = (fields[0], fields[2]) if len(fields) >= 4 else ("", "")
    if mode != GITLINK or not OBJECT_ID.fullmatch(commit):
        where = "the index" if revision is None else revision
        raise SourceError(f"{source.relative} is not a submodule in {where}")
    return commit


def has_commit(repository: Path, commit: str) -> bool:
    return subprocess.run(
        ["git", "-C", str(repository), "cat-file", "-e", f"{commit}^{{commit}}"],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        stdin=subprocess.DEVNULL,
        check=False,
    ).returncode == 0


def is_ancestor(repository: Path, ancestor: str, descendant: str) -> bool:
    return subprocess.run(
        ["git", "-C", str(repository), "merge-base", "--is-ancestor", ancestor, descendant],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        stdin=subprocess.DEVNULL,
        check=False,
    ).returncode == 0


def tree_of(repository: Path, commit: str) -> str:
    return git(repository, "rev-parse", f"{commit}^{{tree}}").strip()


def commit_provenance(repository: Path, base: str, head: str) -> tuple[int, str]:
    import patch_series  # noqa: PLC0415

    try:
        return patch_series.range_provenance(repository, base, head)
    except patch_series.SeriesError as error:
        raise SourceError(str(error)) from None


def problems(
    source: Source,
    repository: Path | None = None,
    *,
    revision: str | None = None,
    provenance: bool = True,
) -> list[str]:
    """What disagrees between the records and the pinned commits.

    ``repository`` holds the commits (by default the submodule) and
    ``revision`` is the outer revision whose pins are read (by default the
    index). ``provenance`` also recomputes a line's commit count and digest.
    """
    repository = repository if repository is not None else source.path
    pin = pinned_commit(source, revision)
    if not has_commit(repository, pin):
        return [f"{source.relative} pins {pin}, which {repository} does not have"]
    found = []
    tree = tree_of(repository, pin)
    if tree != source.final_tree:
        found.append(
            f"{source.relative} pins {pin}, whose tree is {tree}; "
            f"{source.name} records {source.final_tree}"
        )
    upstream = source.values["UML_KERNEL_UPSTREAM_COMMIT"]
    if not has_commit(repository, upstream):
        found.append(
            f"{repository} does not have the upstream commit {upstream}; "
            "fetch the pinned history down to it"
        )
        return found
    if tree_of(repository, upstream) != source.values["UML_KERNEL_UPSTREAM_TREE"]:
        found.append(f"the upstream commit {upstream} does not have the recorded upstream tree")
    if not is_ancestor(repository, upstream, pin):
        found.append(f"{source.relative} pins {pin}, which does not descend from {upstream}")
        return found
    if git(repository, "rev-list", "--merges", f"{upstream}..{pin}").strip():
        found.append(f"the history from {upstream} to {pin} has a merge")
    if source.line is not None:
        line_pin = pinned_commit(source.line, revision)
        if not has_commit(repository, line_pin) or not is_ancestor(repository, line_pin, pin):
            found.append(
                f"{source.relative} pins {pin}, which does not descend from the "
                f"line's pin {line_pin}; rebase the slice's branch onto the line's"
            )
    elif provenance:
        count, digest = commit_provenance(repository, upstream, pin)
        if (str(count), digest) != (source.values[COUNT], source.values[DIGEST]):
            found.append(
                f"the commits from {upstream} to {pin} are {count} with digest {digest}; "
                f"{source.name} records {source.values[COUNT]} with {source.values[DIGEST]}"
            )
    return found


def record(source: Source) -> dict[str, str]:
    """Rewrite the derived values from the checked-out submodule's pinned commit."""
    if not source.checked_out():
        raise SourceError(f"{source.relative} is not checked out")
    pin = pinned_commit(source)
    if not has_commit(source.path, pin):
        raise SourceError(f"{source.relative} pins {pin}, which it does not have")
    updates = {FINAL_TREE: f"'{tree_of(source.path, pin)}'"}
    if source.line is None:
        upstream = source.values["UML_KERNEL_UPSTREAM_COMMIT"]
        if not has_commit(source.path, upstream) or not is_ancestor(source.path, upstream, pin):
            raise SourceError(f"{source.relative} pins {pin}, which does not descend from {upstream}")
        count, digest = commit_provenance(source.path, upstream, pin)
        updates[COUNT] = str(count)
        updates[DIGEST] = f"'{digest}'"
    text = source.identity.read_text(encoding="utf-8")
    for key, value in updates.items():
        text = replace_assignment(
            text, key, value, lambda message: SourceError(f"{source.identity}: {message}"))
    source.identity.write_text(text, encoding="utf-8")
    return {key: value.strip("'") for key, value in updates.items()}


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--root", type=Path, default=ROOT,
                        help="the outer repository (default: this one)")
    commands = parser.add_subparsers(dest="command", required=True)
    check = commands.add_parser("check", help="compare the records with the checked-out submodules")
    check.add_argument("--require", action="store_true",
                       help="fail when a submodule is not checked out")
    record_command = commands.add_parser("record", help="rewrite the derived values")
    for command in (check, record_command):
        command.add_argument("identity", nargs="*", type=Path,
                             help="source.env files (default: every line and slice)")
    arguments = parser.parse_args(argv)
    try:
        root = arguments.root.absolute()
        sources = ([load(path, root) for path in arguments.identity]
                   if arguments.identity else discover(root))
        failed = False
        for source in sources:
            if arguments.command == "record":
                values = record(source)
                print(f"recorded {source.name}: " + ", ".join(
                    f"{key}={value}" for key, value in values.items()))
                continue
            if not source.checked_out():
                print(f"{'missing' if arguments.require else 'skipped'} {source.relative}: "
                      "not checked out")
                failed |= arguments.require
                continue
            found = problems(source)
            for problem in found:
                print(f"kernel_source.py: {problem}", file=sys.stderr)
            if found:
                failed = True
            else:
                print(f"checked {source.relative}: its pin has the tree {source.name} records")
    except SourceError as error:
        print(f"kernel_source.py: {error}", file=sys.stderr)
        return 1
    return 1 if failed else 0


if __name__ == "__main__":
    raise SystemExit(main())
