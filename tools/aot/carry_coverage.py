#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Carry the method lists of partially rewritten OAT files across a rename.

A list (coverage/<file name>.txt, tools/aot/coverage.py) holds digests of
method symbol names, so renaming a Java package leaves none of its methods
listed. This tool reads the names a list's digests stand for in the file it
was made from, applies each OLD=NEW rename to them, and writes the list of the
renamed names:

usage: carry_coverage.py TREE GUEST_PATH... --rename OLD=NEW [--rename ...]

TREE is the directory the guest paths are found under, holding the files the
lists were made from (android/lineage-24/tools/extract-release-files.py). A
digest no name of the file has is refused: the list was made from another file.
"""

__import__("sys").dont_write_bytecode = True

import argparse
import pathlib
import sys

HERE = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))

import coverage  # noqa: E402


def carried(digests: set[str], names: set[str],
            renames: list[tuple[str, str]]) -> tuple[set[str], set[str]]:
    """The digests of the renamed names `digests` stand for, and the digests
    no name stands for."""
    by_digest = {coverage.name_digest(name): name for name in names}
    missing = {digest for digest in digests if digest not in by_digest}
    renamed = set()
    for digest in digests - missing:
        name = by_digest[digest]
        for old, new in renames:
            name = name.replace(old, new)
        renamed.add(coverage.name_digest(name))
    return renamed, missing


def rename_pair(text: str) -> tuple[str, str]:
    old, separator, new = text.partition("=")
    if not separator or not old or not new:
        raise argparse.ArgumentTypeError(f"not OLD=NEW: {text!r}")
    return old, new


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("tree", type=pathlib.Path)
    parser.add_argument("libraries", nargs="+")
    parser.add_argument("--rename", type=rename_pair, action="append", required=True)
    arguments = parser.parse_args(argv)
    import elf64  # noqa: E402

    tree = arguments.tree.resolve()
    for guest_path in arguments.libraries:
        if not guest_path.startswith("/"):
            print(f"{guest_path}: not an absolute guest path", file=sys.stderr)
            return 1
        listed = coverage.coverage_file(guest_path)
        digests = coverage.read_coverage(listed)
        names = set(elf64.Elf((tree / guest_path.lstrip("/")).read_bytes())
                    .debug_function_names().values())
        renamed, missing = carried(digests, names, arguments.rename)
        if missing:
            print(f"{guest_path}: {len(missing)} of {len(digests)} digests name no "
                  "method of the file", file=sys.stderr)
            return 1
        listed.write_text(coverage.HEADER + "".join(
            digest + "\n" for digest in sorted(renamed)))
        print(f"{guest_path}: carried {len(renamed)} method names")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
