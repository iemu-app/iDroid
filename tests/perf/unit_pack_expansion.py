#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""How much host code a linked unit pack holds per byte of the guest code it
lifted (darwin/cpu/arm64/gadgets/units/README.md).

usage: unit_pack_expansion.py BINARY PACK_DIR RANGES.json [--top N]

BINARY is the linked launcher or application, PACK_DIR the
pack_from_coverage.py output it was built from (pack.json lists the modules
in block-index order) and RANGES.json the recording's ranges that pack
lifted. A block's size is the distance from its symbol to the next one in
BINARY. The report gives the block code, the guest code the ranges cover and
their ratio, for the whole pack and for the N modules with the most block
code.
"""

import argparse
import json
import os
import re
import subprocess

# A block's symbol, as C++ mangles B<module index>_<module offset>.
BLOCK = re.compile(r"^_+Z\d+B(\d+)_([0-9a-f]+)")


def block_sizes(nm_lines):
    """{module index: bytes of block code} from `nm -n` lines."""
    symbols = []
    for line in nm_lines:
        fields = line.split()
        if len(fields) == 3:
            symbols.append((int(fields[0], 16), fields[2]))
    sizes = {}
    for (address, name), (following, _) in zip(symbols, symbols[1:]):
        match = BLOCK.match(name)
        if match and following > address:
            index = int(match.group(1))
            sizes[index] = sizes.get(index, 0) + following - address
    return sizes


def covered_bytes(ranges, paths):
    """{module index: guest bytes the ranges cover} for the pack's modules."""
    return {index: sum(end - start for start, end in ranges.get(path, []))
            for index, path in enumerate(paths)}


def main():
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("binary")
    parser.add_argument("pack")
    parser.add_argument("ranges")
    parser.add_argument("--top", type=int, default=10)
    args = parser.parse_args()
    with open(os.path.join(args.pack, "pack.json")) as source:
        paths = [module["path"] for module in json.load(source)["modules"]]
    with open(args.ranges) as source:
        guest = covered_bytes(json.load(source), paths)
    listing = subprocess.run(["nm", "-n", "--defined-only", args.binary], check=True,
                             capture_output=True, text=True, stdin=subprocess.DEVNULL).stdout
    code = block_sizes(listing.splitlines())
    if not code:
        raise SystemExit(f"{args.binary} holds no block of a pack")
    mib = 1 << 20
    total_code, total_guest = sum(code.values()), sum(guest.values())
    print(f"pack: {total_code / mib:.1f} MiB of blocks for {total_guest / mib:.2f} MiB of guest "
          f"code, {total_code / total_guest:.1f}x")
    for index in sorted(code, key=lambda i: -code[i])[:args.top]:
        ratio = code[index] / guest[index] if guest.get(index) else float("nan")
        print(f"{code[index] / mib:8.1f} MiB {ratio:5.1f}x {paths[index]}")


if __name__ == "__main__":
    main()
