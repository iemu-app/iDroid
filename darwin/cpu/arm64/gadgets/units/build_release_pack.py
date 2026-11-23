#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Build a unit pack of a release from a guest coverage recording (README.md).

usage: build_release_pack.py RELEASE COVERAGE WORKDIR [--module PATTERN]...
       [--jobs N]

RELEASE is a release directory and COVERAGE a DARWIN_UML_GUEST_COVERAGE
recording of a run of that release. The steps, each a tool of its own:

1. android/lineage-24/tools/extract-release-files.py --all-code writes every
   ELF file the guest can map to WORKDIR/guest, unless that already holds the
   release's;
2. tests/perf/locate_guest_coverage.py places the recording in them, writing
   WORKDIR/ranges.json;
3. pack_from_coverage.py lifts the covered ranges (of the modules --module
   names, or all) to WORKDIR/pack, for UML_ARM64_UNIT_PACK.
"""

import argparse
import json
import os
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[4]


def run(*command):
    print("+", " ".join(str(part) for part in command), flush=True)
    subprocess.run([sys.executable, "-I", "-B", *map(str, command)], check=True,
                   stdin=subprocess.DEVNULL)


def main():
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("release", type=Path)
    parser.add_argument("coverage", type=Path)
    parser.add_argument("work", type=Path)
    parser.add_argument("--module", action="append", default=[])
    parser.add_argument("--jobs", type=int, default=os.cpu_count())
    args = parser.parse_args()
    release_id = json.loads((args.release / "release-manifest.json").read_text())["release_id"]
    guest = args.work / "guest"
    record = guest / "release-files.json"
    if not record.is_file() or json.loads(record.read_text())["release_id"] != release_id:
        if guest.exists() and any(guest.iterdir()):
            raise SystemExit(f"{guest} holds another release's files; give another WORKDIR")
        run(ROOT / "android/lineage-24/tools/extract-release-files.py", args.release, guest, "--all-code")
    ranges = args.work / "ranges.json"
    run(ROOT / "tests/perf/locate_guest_coverage.py", args.coverage, guest,
        "--strip", guest, "--ranges", ranges, "--top", "20")
    modules = [argument for pattern in args.module for argument in ("--module", pattern)]
    run(HERE / "pack_from_coverage.py", ranges, guest, args.work / "pack", "--jobs", args.jobs, *modules)


if __name__ == "__main__":
    main()
