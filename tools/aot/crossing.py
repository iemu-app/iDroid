#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""The access sites a boot saw cross a page, and the tool that lists them.

Rewritten code probes an access by the page of its last byte, so an access
that crosses a page misses, and a refill cannot hold two pages in one entry:
the instruction steps. At a site this list names, the rewriter adds a path
that moves the access's bytes through a buffer in the frame with the
engine's own transfer, which translates every page before it moves a byte,
so a crossing access completes in rewritten code (rewrite.py: _split_path).

The list, crossing.txt, holds one line per site: the library's guest path,
the site's address in the library (hex) and its instruction word (hex). A
site whose word is not the library's is ignored, so a list made from another
release never names a wrong instruction; it only names fewer.

The list is made from one or more diagnostics boots' reports
(DARWIN_UML_AOT_REPORT, their `step` lines: library index, address, count),
each with the libraries.txt of the build that wrote it (index, guest path,
host file):

usage: crossing.py REPORT LIBRARIES_TXT [REPORT LIBRARIES_TXT ...]
                   [--min-steps N] [--out FILE]

A site is listed when its word is a load or store the rewriter probes and a
boot stepped it at least N times (1000 by default): a crossing, or a fault,
which the added path leaves to the refill as before. The list is the union
over the boots, since which sites cross depends on where a boot's stacks and
buffers fall.
"""

from __future__ import annotations

__import__("sys").dont_write_bytecode = True

import argparse
import pathlib
import struct
import sys

HERE = pathlib.Path(__file__).resolve().parent
CROSSING_FILE = HERE / "crossing.txt"
HEADER = ("# Access sites a diagnostics boot stepped, mostly crossing a page: "
          "guest path,\n# address and instruction word "
          "(tools/aot/crossing.py).\n")
# The decode classes of the loads and stores the rewriter probes
# (rewrite.py: MEM_CLASSES without the literal loads, which never split).
PROBED_CLASSES = {
    "ldst_pos", "ldst_unscaled", "ldst_immpre", "ldst_immpost",
    "ldstpair_off", "ldstpair_pre", "ldstpair_post", "ldstnapair_offs",
}


def read_crossing(path: pathlib.Path) -> dict[str, dict[int, int]]:
    """The sites a list names, by guest path; none when it does not exist.
    A line that is not a site is refused."""
    sites: dict[str, dict[int, int]] = {}
    if not path.is_file():
        return sites
    for number, line in enumerate(path.read_text().splitlines(), 1):
        if not line or line.startswith("#"):
            continue
        fields = line.split()
        try:
            if len(fields) != 3 or not fields[0].startswith("/"):
                raise ValueError
            address, word = int(fields[1], 16), int(fields[2], 16)
            if address % 4 or not 0 <= word < 1 << 32:
                raise ValueError
        except ValueError:
            raise ValueError(f"{path}:{number}: not a site: {line!r}") from None
        sites.setdefault(fields[0], {})[address] = word
    return sites


def format_crossing(sites: dict[str, dict[int, int]]) -> str:
    lines = [HEADER]
    for guest in sorted(sites):
        for address in sorted(sites[guest]):
            lines.append(f"{guest} {address:#x} {sites[guest][address]:08x}\n")
    return "".join(lines)


def stepped_sites(report: str, libraries: dict[int, tuple[str, str]],
                  minimum: int) -> dict[str, dict[int, int]]:
    """The probed loads and stores a report's step lines name at least
    `minimum` times, with their words read from the libraries' files."""
    import a64decode
    import elf64
    decoder = a64decode.Decoder(a64decode.DEFAULT_TABLE)
    files: dict[str, elf64.Elf] = {}
    sites: dict[str, dict[int, int]] = {}
    for line in report.splitlines():
        fields = line.split()
        if len(fields) != 4 or fields[0] != "step":
            continue
        index, address, count = int(fields[1]), int(fields[2], 16), \
            int(fields[3])
        if count < minimum or index not in libraries:
            continue
        guest, host = libraries[index]
        if guest.startswith("/aot-test/"):
            continue
        if host not in files:
            files[host] = elf64.Elf(pathlib.Path(host).read_bytes())
        word = struct.unpack("<I", files[host].read_vaddr(address, 4))[0]
        encoding = decoder.decode(word)
        if encoding is None or encoding.decode_class not in PROBED_CLASSES:
            continue
        sites.setdefault(guest, {})[address] = word
    return sites


def read_libraries(path: pathlib.Path) -> dict[int, tuple[str, str]]:
    libraries = {}
    for line in path.read_text().splitlines():
        index, guest, host = line.split("\t")
        libraries[int(index)] = (guest, host)
    return libraries


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawTextHelpFormatter)
    parser.add_argument("inputs", type=pathlib.Path, nargs="+",
                        metavar="REPORT LIBRARIES_TXT")
    parser.add_argument("--min-steps", type=int, default=1000)
    parser.add_argument("--out", type=pathlib.Path, default=CROSSING_FILE)
    arguments = parser.parse_args(argv)
    if len(arguments.inputs) % 2:
        parser.error("each report needs the libraries.txt of its build")
    sys.path.insert(0, str(HERE))
    sites: dict[str, dict[int, int]] = {}
    for report, libraries in zip(arguments.inputs[0::2],
                                 arguments.inputs[1::2]):
        found = stepped_sites(report.read_text(), read_libraries(libraries),
                              arguments.min_steps)
        for guest, words in found.items():
            sites.setdefault(guest, {}).update(words)
    arguments.out.write_text(format_crossing(sites))
    print(f"crossing.py: {sum(map(len, sites.values()))} sites in "
          f"{len(sites)} libraries", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())
