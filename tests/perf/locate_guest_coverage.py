#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Place a DARWIN_UML_GUEST_COVERAGE recording in the guest's ELF files.

The recording holds the instruction words of every A64 block the gadget
engine translated, with each address space (generation) and guest PC it was
translated at (darwin/cpu/arm64/gadgets/guest_coverage.hpp). The files given
here (libraries, executables and ART's oat files; directories are searched
recursively) are searched for each block's words. A block found in one place
only is an anchor: it gives where its file is loaded in the address spaces
that ran it. Every recorded place is then put in the file loaded around its
PC in its address space, and its words checked there, so code that occurs in
many files (an ART method prologue, a library several APEXes carry) counts
only where it ran. Blocks of one instruction, and code the guest made at run
time, are not placed. Files with the same bytes (a library several APEXes
carry) are searched as one, under the first of their paths in sorted order:
otherwise none of their blocks would be found in one place only, and a unit
pack matches code by its bytes, not by its path.

The report gives, per file, the bytes of code the run covered against the
file's code; --ranges writes the covered address ranges per file as JSON.

usage: locate_guest_coverage.py COVERAGE ELF_OR_DIR... [--top N] [--ranges FILE]
       [--strip PREFIX]
"""

from __future__ import annotations
# Standalone runners must not leave source-adjacent bytecode caches.
__import__("sys").dont_write_bytecode = True

import argparse
import array
import bisect
import collections
import hashlib
import json
import multiprocessing
import pathlib
import struct
import sys

MAGIC = 0x5643474B  # "KGCV"
SHF_EXECINSTR = 0x4
SHT_NOBITS = 8
# A block found more often than this in one file anchors nothing there.
MOST_MATCHES = 8


def read_coverage(path: pathlib.Path) -> tuple[list[bytes], list[tuple[int, int, int]]]:
    """The distinct blocks' words, as bytes, and the places: (generation, PC, block)."""
    data = path.read_bytes()
    if len(data) < 12 or struct.unpack_from("<II", data, 0) != (MAGIC, 2):
        raise SystemExit(f"{path}: not a guest coverage recording of version 2")
    (count,) = struct.unpack_from("<I", data, 8)
    offset = 12
    blocks: list[bytes] = []
    for _ in range(count):
        (words,) = struct.unpack_from("<I", data, offset)
        offset += 4
        blocks.append(data[offset:offset + 4 * words])
        offset += 4 * words
    (places_count,) = struct.unpack_from("<Q", data, offset)
    offset += 8
    places = [struct.unpack_from("<QQI", data, offset + 20 * index) for index in range(places_count)]
    return blocks, places


def code_sections(data: bytes) -> list[tuple[int, bytes]]:
    """The executable sections of a 64-bit little-endian ELF: (address, bytes)."""
    if data[:4] != b"\x7fELF" or data[4] != 2 or data[5] != 1:
        return []
    shoff = struct.unpack_from("<Q", data, 40)[0]
    shentsize, shnum = struct.unpack_from("<HH", data, 58)
    sections = []
    for index in range(shnum):
        base = shoff + index * shentsize
        if base + 64 > len(data):
            break
        stype, flags, address, offset, size = struct.unpack_from("<IQQQQ", data, base + 4)
        if flags & SHF_EXECINSTR and stype != SHT_NOBITS and size >= 8:
            sections.append((address, data[offset:offset + size]))
    return sections


def elf_files(arguments: list[pathlib.Path]) -> tuple[list[pathlib.Path], int]:
    """The ELF files, one path per content, and how many copies were left out."""
    found = []
    seen: set[bytes] = set()
    copies = 0
    for argument in arguments:
        paths = sorted(argument.rglob("*")) if argument.is_dir() else [argument]
        for path in paths:
            if path.is_file() and not path.is_symlink():
                try:
                    data = path.read_bytes()
                except OSError:
                    continue
                if data[:4] != b"\x7fELF":
                    continue
                digest = hashlib.sha256(data).digest()
                if digest in seen:
                    copies += 1
                    continue
                seen.add(digest)
                found.append(path)
    return found, copies


def merge(ranges: list[tuple[int, int]]) -> list[tuple[int, int]]:
    merged: list[tuple[int, int]] = []
    for start, end in sorted(ranges):
        if merged and start <= merged[-1][1]:
            merged[-1] = (merged[-1][0], max(merged[-1][1], end))
        else:
            merged.append((start, end))
    return merged


# The blocks and their index, shared with the workers a fork makes. A block
# is looked up by its first two words read as one u64, then by the next two
# (zero for a block of fewer than four words), which keeps the candidates few
# even for the many blocks that start with a common prologue.
BLOCKS: list[bytes] = []
INDEX: dict[int, dict[int, list[int]]] = {}


def build_index(blocks: list[bytes]) -> None:
    BLOCKS[:] = blocks
    INDEX.clear()
    for number, words in enumerate(blocks):
        if len(words) < 8:
            continue
        second = struct.unpack_from("<Q", words, 8)[0] if len(words) >= 16 else 0
        INDEX.setdefault(struct.unpack_from("<Q", words, 0)[0], {}).setdefault(second, []).append(number)


def search(path: pathlib.Path):
    """Where blocks occur in one file: the file, its code span, and per block
    found at most MOST_MATCHES times the addresses, with how many blocks were
    found more often."""
    try:
        data = path.read_bytes()
    except OSError:
        return None
    sections = code_sections(data)
    if not sections:
        return None
    found: dict[int, list[int]] = collections.defaultdict(list)
    for address, code in sections:
        for phase in (0, 4):
            usable = (len(code) - phase) // 8 * 8
            if usable <= 0:
                continue
            keys = array.array("Q")
            keys.frombytes(code[phase:phase + usable])
            if sys.byteorder != "little":
                keys.byteswap()
            last = len(keys) - 1
            for position, key in enumerate(keys):
                nexts = INDEX.get(key)
                if nexts is None:
                    continue
                start = phase + 8 * position
                following = keys[position + 1] if position < last else -1
                for second in {following, 0}:
                    for number in nexts.get(second, ()):
                        words = BLOCKS[number]
                        if code[start:start + len(words)] == words:
                            found[number].append(address + start)
    crowded = sum(1 for addresses in found.values() if len(addresses) > MOST_MATCHES)
    kept = {number: addresses for number, addresses in found.items() if len(addresses) <= MOST_MATCHES}
    low = min(address for address, _ in sections)
    high = max(address + len(code) for address, code in sections)
    return str(path), sum(len(code) for _, code in sections), low, high, kept, crowded


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("coverage", type=pathlib.Path)
    parser.add_argument("elves", type=pathlib.Path, nargs="+")
    parser.add_argument("--top", type=int, default=40)
    parser.add_argument("--ranges", type=pathlib.Path, help="write the covered ranges per file as JSON")
    parser.add_argument("--strip", default="", help="prefix to take off the file names reported")
    arguments = parser.parse_args()

    blocks, places = read_coverage(arguments.coverage)
    build_index(blocks)
    files, copies = elf_files(arguments.elves)
    # Largest first, so that a big file does not finish the run alone.
    files.sort(key=lambda path: path.stat().st_size, reverse=True)
    spans: dict[str, tuple[int, int, int]] = {}
    occurrences: dict[int, list[tuple[str, int]]] = collections.defaultdict(list)
    crowded: set[int] = set()
    with multiprocessing.get_context("fork").Pool() as pool:
        for result in pool.imap_unordered(search, files):
            if result is None:
                continue
            name, size, low, high, kept, _ = result
            spans[name] = (size, low, high)
            for number, addresses in kept.items():
                occurrences[number].extend((name, address) for address in addresses)

    # Anchors: blocks found once in all the files. Each place of one gives
    # where its file is loaded in that address space; an address space may
    # have loaded a file at several places over its life, so every one is
    # kept, and a place is tried at each until its words are found there.
    anchors = {number: found[0] for number, found in occurrences.items() if len(found) == 1}
    bases: set[tuple[int, str, int]] = set()
    for generation, pc, number in places:
        anchor = anchors.get(number)
        if anchor is not None:
            bases.add((generation, anchor[0], pc - anchor[1]))
    bucket = 1 << 16
    in_space: dict[tuple[int, int], list[tuple[int, int, int, str]]] = collections.defaultdict(list)
    anywhere: dict[int, set[tuple[int, int, int, str]]] = collections.defaultdict(set)
    for generation, name, base in bases:
        _, low, high = spans[name]
        entry = (base + low, base + high, base, name)
        for number in range((base + low) // bucket, (base + high - 1) // bucket + 1):
            in_space[(generation, number)].append(entry)
            anywhere[number].add(entry)

    # Every place, in a file loaded around it, checked against the file's words.
    code_of: dict[str, list[tuple[int, bytes]]] = {}

    def found_at(name: str, address: int, words: bytes) -> bool:
        if name not in code_of:
            code_of[name] = code_sections(pathlib.Path(name).read_bytes())
        for section_address, code in code_of[name]:
            offset = address - section_address
            if 0 <= offset < len(code):
                return code[offset:offset + len(words)] == words
        return False

    covered: dict[str, list[tuple[int, int]]] = collections.defaultdict(list)
    unplaced = unplaced_bytes = elsewhere = 0
    for generation, pc, number in places:
        words = blocks[number]
        if len(words) < 8:
            continue
        placed = False
        for candidates, other in ((in_space.get((generation, pc // bucket), ()), False),
                                  (anywhere.get(pc // bucket, ()), True)):
            for start, end, base, name in candidates:
                if start <= pc < end and found_at(name, pc - base, words):
                    covered[name].append((pc - base, pc - base + len(words)))
                    placed = True
                    elsewhere += other
                    break
            if placed:
                break
        if not placed:
            unplaced += 1
            unplaced_bytes += len(words)

    rows = []
    for name, ranges in covered.items():
        merged = merge(ranges)
        covered[name] = merged
        rows.append((sum(end - start for start, end in merged), spans[name][0], len(merged), name))
    rows.sort(reverse=True)
    covered_total = sum(row[0] for row in rows)
    code_total = sum(size for size, _, _ in spans.values())
    strip = arguments.strip
    show = (lambda name: name[len(strip):] if strip and name.startswith(strip) else name)
    kinds = collections.Counter()
    for bytes_covered, _, _, name in rows:
        kinds["oat" if name.endswith((".oat", ".odex")) else "so" if name.endswith(".so") else "exe"] += bytes_covered
    print(f"blocks {len(blocks)} distinct at {len(places)} places; anchors {len(anchors)}; "
          f"loads found {len(bases)}")
    print(f"places placed by another address space's load {elsewhere}; not placed {unplaced} "
          f"({unplaced_bytes / 1048576:.1f} MiB, code made at run time or in a load no anchor found)")
    print(f"files with code {len(spans)} ({code_total / 1048576:.1f} MiB, {copies} copies left out); "
          f"covered {len(rows)} files, "
          f"{covered_total / 1048576:.2f} MiB ({100 * covered_total / max(1, code_total):.1f}%): "
          + ", ".join(f"{kind} {size / 1048576:.2f} MiB" for kind, size in kinds.most_common()))
    print(f"{'covered':>10} {'of':>10} {'share':>6} {'ranges':>7}  file")
    for bytes_covered, size, count, name in rows[:arguments.top]:
        print(f"{bytes_covered / 1024:9.0f}K {size / 1024:9.0f}K {100 * bytes_covered / size:5.1f}% {count:7d}  {show(name)}")
    if arguments.ranges:
        arguments.ranges.write_text(json.dumps(
            {show(name): [[start, end] for start, end in ranges] for name, ranges in sorted(covered.items())}))
    return 0


if __name__ == "__main__":
    sys.exit(main())
