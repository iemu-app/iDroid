#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""A unit pack from a coverage recording, on a synthetic guest library.

tests/perf/locate_guest_coverage.py places a recorded block in one of two
byte-identical copies of the library (copies are searched as one, under the
first path), and darwin/cpu/arm64/gadgets/units/pack_from_coverage.py lifts
the range into a split pack whose pack.json names the release, the ranges and
the module, with the floating-point instruction's text from the host
toolchain's disassembler. A second run replaces the pack, or one a run left
halfway, and a directory holding anything else is refused.
tests/perf/unit_pack_expansion.py sizes blocks by their mangled symbols.
"""

from __future__ import annotations

__import__("sys").dont_write_bytecode = True

import argparse
import hashlib
import importlib.util
import json
import struct
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
CODE_OFFSET = 0x1000
# add x0, x0, #1; fadd d0, d0, d1; ret
CODE = struct.pack("<III", 0x91000400, 0x1E612800, 0xD65F03C0)
LOAD_BASE = 0x7F0000000000


def library(code: bytes = CODE) -> bytes:
    """A 64-bit AArch64 ELF with `code` at CODE_OFFSET, in one executable
    segment and one executable section."""
    size = CODE_OFFSET + len(code)
    section_headers = size + (-size % 8)
    data = bytearray(section_headers + 2 * 64)
    data[:16] = b"\x7fELF\x02\x01\x01" + bytes(9)
    struct.pack_into("<HHIQQQIHHHHHH", data, 16, 3, 183, 1, 0, 64, section_headers,
                     0, 64, 56, 1, 64, 2, 0)
    struct.pack_into("<IIQQQQQQ", data, 64, 1, 5, 0, 0, 0, size, size, 0x1000)
    data[CODE_OFFSET:size] = code
    struct.pack_into("<IIQQQQIIQQ", data, section_headers + 64, 0, 1, 0x6, CODE_OFFSET,
                     CODE_OFFSET, len(code), 0, 0, 4, 0)
    return bytes(data)


def coverage() -> bytes:
    """A version-2 recording of the one block, run once at LOAD_BASE."""
    out = struct.pack("<III", 0x5643474B, 2, 1) + struct.pack("<I", 3) + CODE
    return out + struct.pack("<Q", 1) + struct.pack("<QQI", 1, LOAD_BASE + CODE_OFFSET, 0)


def run(script: str, *arguments: str) -> subprocess.CompletedProcess:
    return subprocess.run([sys.executable, "-I", "-B", str(ROOT / script), *arguments],
                          stdin=subprocess.DEVNULL, capture_output=True, text=True, check=False)


class UnitPackTests(unittest.TestCase):
    def test_coverage_to_pack(self) -> None:
        scratch = Path(self.enterContext(tempfile.TemporaryDirectory()))
        guest = scratch / "guest"
        for path in ("system/lib64/libt.so", "apex/com.example/lib64/libt.so"):
            (guest / path).parent.mkdir(parents=True)
            (guest / path).write_bytes(library())
        (guest / "release-files.json").write_text(json.dumps({"release_id": "test-r1", "files": {}}))
        (scratch / "coverage.bin").write_bytes(coverage())

        located = run("tests/perf/locate_guest_coverage.py", str(scratch / "coverage.bin"), str(guest),
                      "--strip", str(guest), "--ranges", str(scratch / "ranges.json"))
        self.assertEqual(located.returncode, 0, located.stderr)
        self.assertIn("1 copies left out", located.stdout)
        ranges = json.loads((scratch / "ranges.json").read_text())
        self.assertEqual(ranges, {"/apex/com.example/lib64/libt.so": [[CODE_OFFSET, CODE_OFFSET + len(CODE)]]})

        pack = scratch / "pack"
        lifted = run("darwin/cpu/arm64/gadgets/units/pack_from_coverage.py", str(scratch / "ranges.json"),
                     str(guest), str(pack), "--jobs", "2")
        self.assertEqual(lifted.returncode, 0, lifted.stderr)
        self.assertEqual(sorted(path.name for path in pack.iterdir()),
                         ["blocks_0_0.cpp", "pack.json", "pages.cpp", "units.h"])
        record = json.loads((pack / "pack.json").read_text())
        self.assertEqual(record["release_id"], "test-r1")
        self.assertEqual(record["ranges_sha256"],
                         hashlib.sha256((scratch / "ranges.json").read_bytes()).hexdigest())
        self.assertEqual(record["modules"], [{"path": "/apex/com.example/lib64/libt.so",
                                              "sha256": hashlib.sha256(library()).hexdigest(),
                                              "blocks": 1}])
        blocks = (pack / "blocks_0_0.cpp").read_text()
        self.assertIn("B0_1000", blocks)
        self.assertIn('"fadd %d', blocks)
        self.assertIn("E0_1000[] = {", blocks)
        self.assertIn("UML_UNIT_ENTRIES E0_1000[];", (pack / "pages.cpp").read_text())
        self.assertNotIn("B0_", (pack / "units.h").read_text())

        again = run("darwin/cpu/arm64/gadgets/units/pack_from_coverage.py", str(scratch / "ranges.json"),
                    str(guest), str(pack))
        self.assertEqual(again.returncode, 0, again.stderr)
        # A run that stopped halfway left its mark and some of its files.
        (pack / "pack.json").write_text('{"complete": false}\n')
        (pack / "pages.cpp").unlink()
        (pack / "blocks_9_0.cpp").write_text("")
        resumed = run("darwin/cpu/arm64/gadgets/units/pack_from_coverage.py", str(scratch / "ranges.json"),
                      str(guest), str(pack))
        self.assertEqual(resumed.returncode, 0, resumed.stderr)
        self.assertEqual(sorted(path.name for path in pack.iterdir()),
                         ["blocks_0_0.cpp", "pack.json", "pages.cpp", "units.h"])
        (pack / "notes.txt").write_text("someone else's\n")
        refused = run("darwin/cpu/arm64/gadgets/units/pack_from_coverage.py", str(scratch / "ranges.json"),
                      str(guest), str(pack))
        self.assertNotEqual(refused.returncode, 0)
        self.assertIn("notes.txt", refused.stderr)
        self.assertTrue((pack / "notes.txt").is_file())

    def test_mops_registers_reach_cpu_state(self) -> None:
        # cpyfp [x0]!, [x1]!, x2!; ret: the runtime runs the stage on
        # CpuState, so the pinned x0 and x1 must be there before it.
        spec = importlib.util.spec_from_file_location(
            "lift_a64", ROOT / "darwin/cpu/arm64/gadgets/units/lift_a64.py")
        lift_a64 = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(lift_a64)
        scratch = Path(self.enterContext(tempfile.TemporaryDirectory()))
        (scratch / "libm.so").write_bytes(library(struct.pack("<II", 0x19010440, 0xD65F03C0)))
        lifter = lift_a64.Lifter(0, str(scratch / "libm.so"))
        lifter.lift([f"{CODE_OFFSET:#x}:{CODE_OFFSET + 8:#x}"])
        text = "\n".join(lifter.definitions())
        call = text.index("uml_unit_mops(c, 0x19010440U)")
        for register in (0, 1):
            self.assertLess(text.index(f"s->x[{register}] = X{register};"), call)

    def test_expansion_report(self) -> None:
        spec = importlib.util.spec_from_file_location(
            "unit_pack_expansion", ROOT / "tests/perf/unit_pack_expansion.py")
        expansion = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(expansion)
        listing = ["0000000100000000 T __mh_execute_header",
                   "0000000100001000 t __Z7B0_1000P16uml_unit_contextyy",
                   "0000000100001040 t __Z7B0_1010P16uml_unit_contextyy",
                   "0000000100001100 t __Z7B1_2000P16uml_unit_contextyy",
                   "0000000100001180 T _uml_unit_register_pack"]
        self.assertEqual(expansion.block_sizes(listing), {0: 0x100, 1: 0x80})
        self.assertEqual(expansion.covered_bytes({"/a.so": [[0x1000, 0x1020]], "/c.so": [[0, 4]]},
                                                 ["/a.so", "/b.so"]), {0: 0x20, 1: 0})


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--source-root", type=Path, default=ROOT)
    arguments, rest = parser.parse_known_args()
    globals()["ROOT"] = arguments.source_root.resolve()
    unittest.main(argv=[sys.argv[0], *rest], verbosity=2)


if __name__ == "__main__":
    main()
