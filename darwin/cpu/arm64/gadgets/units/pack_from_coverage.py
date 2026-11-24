#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Lift the code a guest coverage recording ran into a unit pack (README.md).

usage: pack_from_coverage.py RANGES.json ROOT OUTDIR [--module PATTERN]...
       [--chunk-bytes N] [--jobs N] [--counted]

RANGES.json is what tests/perf/locate_guest_coverage.py --ranges writes: each
guest path with the address ranges the run covered. ROOT holds the guest's
files at their guest paths (android/lineage-24/tools/extract-release-files.py
writes them from a release). Each covered range is lifted as one function,
and a module's ranges share its blocks, so a call between them is native.
Only the modules a --module pattern (fnmatch, on the guest path) names are
lifted, or all of them without one, each in a worker of its own. OUTDIR
receives the pack split into files of about N bytes of source each (1 MiB
by default, which bounds each compiler's memory), for UML_ARM64_UNIT_PACK,
and pack.json: the release ROOT came from (its release-files.json), the
digest of RANGES.json, and each lifted module's path, digest and block count.
A pack already in OUTDIR, or one a run left halfway, is replaced. --counted
lifts blocks that count what they retire, for the lockstep checker.
"""

import argparse
import fnmatch
import hashlib
import json
import multiprocessing
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import lift_a64  # noqa: E402

PACK_RECORD = "pack.json"


def lift_module(job):
    """One module in a worker: its block files written, and what the index
    needs of it."""
    index, path, local, ranges, output, chunk_bytes, counted = job
    lifter = lift_a64.Lifter(index, local)
    lifter.linkage = "UML_UNIT_BLOCK"
    lifter.counted = counted
    lifter.lift([f"{start:#x}:{end:#x}" for start, end in ranges])
    files = lift_a64.write_blocks(lifter, output, chunk_bytes)
    with open(local, "rb") as module:
        digest = hashlib.sha256(module.read()).hexdigest()
    return (index, path, lift_a64.Tables(lifter), files, len(lifter.blocks), digest)


def clear_previous(output):
    """Removes the files of a pack pack_from_coverage.py wrote before, and
    refuses a directory that holds anything else."""
    names = os.listdir(output)
    if not names:
        return
    if PACK_RECORD not in names:
        raise SystemExit(f"{output} is not empty and holds no {PACK_RECORD}")
    for name in names:
        if name in (PACK_RECORD, "units.h", "pages.cpp") or \
                (name.startswith("blocks_") and name.endswith(".cpp")):
            os.remove(os.path.join(output, name))
        else:
            raise SystemExit(f"{output} holds {name}, which is no pack's")


def main():
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("ranges")
    parser.add_argument("root")
    parser.add_argument("output")
    parser.add_argument("--module", action="append", default=[])
    parser.add_argument("--chunk-bytes", type=int, default=lift_a64.CHUNK_BYTES)
    parser.add_argument("--jobs", type=int, default=os.cpu_count())
    parser.add_argument("--counted", action="store_true")
    args = parser.parse_args()
    with open(args.ranges, "rb") as source:
        ranges_bytes = source.read()
    covered = json.loads(ranges_bytes)
    os.makedirs(args.output, exist_ok=True)
    clear_previous(args.output)
    # Until the record below replaces it, this marks the files that follow
    # as a pack's, so a run that stops halfway leaves one a rerun replaces.
    with open(os.path.join(args.output, PACK_RECORD), "w") as out:
        out.write(json.dumps({"complete": False}) + "\n")
    jobs = []
    for path in sorted(covered):
        if args.module and not any(fnmatch.fnmatch(path, pattern) for pattern in args.module):
            continue
        local = os.path.join(args.root, path.lstrip("/"))
        if not os.path.isfile(local):
            raise SystemExit(f"{path}: not under {args.root}")
        jobs.append((len(jobs), path, local, covered[path], args.output, args.chunk_bytes,
                     args.counted))
    # Largest first, so that a big module does not finish the run alone.
    order = sorted(jobs, key=lambda job: -sum(end - start for start, end in job[3]))
    results = []
    with multiprocessing.get_context("fork").Pool(args.jobs) as pool:
        for result in pool.imap_unordered(lift_module, order):
            results.append(result)
            print(f"{result[1]}: {result[4]} blocks", flush=True)
    results.sort()
    lift_a64.write_index([(result[1], result[2]) for result in results], args.output)
    release = None
    record_path = os.path.join(args.root, "release-files.json")
    if os.path.isfile(record_path):
        with open(record_path) as source:
            release = json.load(source)["release_id"]
    record = {
        "release_id": release,
        "counted": args.counted,
        "ranges_sha256": hashlib.sha256(ranges_bytes).hexdigest(),
        "modules": [{"path": result[1], "sha256": result[5], "blocks": result[4]} for result in results],
    }
    with open(os.path.join(args.output, PACK_RECORD), "w") as out:
        out.write(json.dumps(record, indent=1) + "\n")
    files = sum(result[3] for result in results) + 1
    blocks = sum(result[4] for result in results)
    print(f"{len(results)} modules, {blocks} blocks in {files} files under {args.output}")


if __name__ == "__main__":
    main()
