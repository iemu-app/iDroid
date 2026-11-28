#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""The methods of a partially rewritten OAT file, and the tool that lists them.

A `partial` library of libraries.txt is rewritten for the methods a boot ran
in the gadget engine only; the rest stays with the engine. Its list,
coverage/<file name>.txt, holds one line per method: the first 16 hex digits
of the SHA-256 of the method's symbol name in the file's .gnu_debugdata, so
the list stays valid while a release recompiles the file and moves its code.
Overloads share a name, so a listed name selects all of them.

The lists are made from a guest coverage recording (DARWIN_UML_GUEST_COVERAGE,
placed by tests/perf/locate_guest_coverage.py --ranges) and the guest's
files (android/lineage-24/tools/extract-release-files.py):

usage: coverage.py RANGES.json TREE GUEST_PATH...

TREE is the directory the guest paths are found under; the ranges file names
each file under it. A method any covered range overlaps is listed.
"""

from __future__ import annotations

__import__("sys").dont_write_bytecode = True

import argparse
import bisect
import hashlib
import json
import pathlib
import sys

HERE = pathlib.Path(__file__).resolve().parent
COVERAGE_DIR = HERE / "coverage"
HEADER = ("# Methods a boot ran in the gadget engine, by the first 16 hex "
          "digits of the\n# SHA-256 of each symbol name "
          "(tools/aot/coverage.py).\n")


def name_digest(name: str) -> str:
    return hashlib.sha256(name.encode("utf-8")).hexdigest()[:16]


def coverage_file(guest_path: str) -> pathlib.Path:
    return COVERAGE_DIR / (guest_path.rsplit("/", 1)[-1] + ".txt")


def read_coverage(path: pathlib.Path) -> set[str]:
    """The digests a list holds; a line that is not one is refused."""
    digests: set[str] = set()
    for line in path.read_text().splitlines():
        if not line or line.startswith("#"):
            continue
        if len(line) != 16 or any(c not in "0123456789abcdef" for c in line):
            raise ValueError(f"{path}: not a method digest: {line!r}")
        digests.add(line)
    return digests


def covered_names(functions, names: dict[int, str],
                  ranges: list[list[int]]) -> set[str]:
    """The names of the functions any of `ranges` overlaps."""
    spans = sorted((begin, end) for begin, end in ranges)
    starts = [begin for begin, _ in spans]
    found: set[str] = set()
    for function in functions:
        name = names.get(function.start)
        if name is None:
            continue
        # The last range that starts before the function ends, and the
        # ranges before it, are the only ones that can overlap it.
        index = bisect.bisect_left(starts, function.end) - 1
        while index >= 0:
            begin, end = spans[index]
            if end <= function.start:
                break
            if begin < function.end:
                found.add(name)
                break
            index -= 1
    return found


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("ranges", type=pathlib.Path)
    parser.add_argument("tree", type=pathlib.Path)
    parser.add_argument("libraries", nargs="+")
    arguments = parser.parse_args(argv)
    sys.path.insert(0, str(HERE))
    import elf64  # noqa: E402

    recorded = json.loads(arguments.ranges.read_text())
    tree = arguments.tree.resolve()
    by_file = {pathlib.Path(key).resolve(): value
               for key, value in recorded.items()}
    COVERAGE_DIR.mkdir(exist_ok=True)
    for guest_path in arguments.libraries:
        if not guest_path.startswith("/"):
            print(f"{guest_path}: not an absolute guest path", file=sys.stderr)
            return 1
        file = tree / guest_path.lstrip("/")
        ranges = by_file.get(file.resolve())
        if ranges is None:
            print(f"{guest_path}: the recording covers none of it",
                  file=sys.stderr)
            return 1
        elf = elf64.Elf(file.read_bytes())
        names = elf.debug_function_names()
        if not names:
            print(f"{guest_path}: no method symbols", file=sys.stderr)
            return 1
        covered = covered_names(elf.functions(), names, ranges)
        digests = sorted({name_digest(name) for name in covered})
        coverage_file(guest_path).write_text(HEADER + "".join(
            digest + "\n" for digest in digests))
        print(f"{guest_path}: {len(covered)} of {len(set(names.values()))} "
              f"method names, {len(digests)} digests")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
