#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Lift the code a guest coverage recording ran into a unit pack (README.md).

usage: pack_from_coverage.py RANGES.json ROOT OUTDIR [--module PATTERN]...
       [--chunk N]

RANGES.json is what tests/perf/locate_guest_coverage.py --ranges writes: each
guest path with the address ranges the run covered. ROOT holds the guest's
files at their guest paths. Each covered range is lifted as one function, and
a module's ranges share its blocks, so a call between them is native. Only
the modules a --module pattern (fnmatch, on the guest path) names are lifted,
or all of them without one. OUTDIR receives the pack split into files of N
blocks each, for UML_ARM64_UNIT_PACK.
"""

import argparse
import fnmatch
import json
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import lift_a64  # noqa: E402


def main():
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("ranges")
    parser.add_argument("root")
    parser.add_argument("output")
    parser.add_argument("--module", action="append", default=[])
    parser.add_argument("--chunk", type=int, default=2000)
    args = parser.parse_args()
    covered = json.load(open(args.ranges))
    modules = []
    for path in sorted(covered):
        if args.module and not any(fnmatch.fnmatch(path, pattern) for pattern in args.module):
            continue
        local = os.path.join(args.root, path.lstrip("/"))
        if not os.path.isfile(local):
            print(f"{path}: not under {args.root}", file=sys.stderr)
            continue
        lifter = lift_a64.Lifter(len(modules), local)
        lifter.linkage = "UML_UNIT_BLOCK"
        lifter.lift([f"{start:#x}:{end:#x}" for start, end in covered[path]])
        modules.append((path, lifter))
        print(f"{path}: {len(covered[path])} ranges, {len(lifter.blocks)} blocks")
    files = lift_a64.render_directory(modules, args.output, args.chunk)
    print(f"{len(modules)} modules in {files} files under {args.output}")


if __name__ == "__main__":
    main()
