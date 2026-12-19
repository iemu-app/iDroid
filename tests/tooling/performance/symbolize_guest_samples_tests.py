#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Contract of the offline guest-sample symbolizer on a synthetic ELF."""

from __future__ import annotations

# Standalone runners must not leave source-adjacent bytecode caches.
__import__("sys").dont_write_bytecode = True

import contextlib
import importlib.util
import io
import lzma
import pathlib
import struct
import sys
import tempfile
import unittest
from unittest import mock


SCRIPT = pathlib.Path(__file__).resolve().parents[2] / "perf/symbolize_guest_samples.py"
SPEC = importlib.util.spec_from_file_location("symbolize_guest_samples", SCRIPT)
assert SPEC is not None and SPEC.loader is not None
symbolize = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = symbolize  # dataclasses resolve their module by name
SPEC.loader.exec_module(symbolize)

TEXT_VADDR = 0x10000
# Two functions of eight instructions each, distinct words throughout.
FIRST = [0x91000400 + i for i in range(8)]
SECOND = [0xD1000400 + i for i in range(8)]


# (name, st_info, section index, value, size): two global functions in .text
# and an arm64 mapping symbol, which the symbolizer must ignore.
SYMBOLS = [
    ("first", 0x12, 1, TEXT_VADDR, 32),
    ("second", 0x12, 1, TEXT_VADDR + 32, 32),
    ("$x", 0, 1, TEXT_VADDR, 0),
]


def build_elf(
    symbols: list[tuple[str, int, int, int, int]] = SYMBOLS,
    debugdata: bytes | None = None,
    text: bool = True,
) -> bytes:
    """An ELF64 with .text (and its PT_LOAD) unless text is false, a .symtab,
    and a .gnu_debugdata section when debugdata is given."""
    code = struct.pack(f"<{len(FIRST + SECOND)}I", *(FIRST + SECOND)) if text else b""
    strtab = b"\0"
    table = [struct.pack("<IBBHQQ", 0, 0, 0, 0, 0, 0)]
    for name, info, index, value, size in symbols:
        table.append(struct.pack("<IBBHQQ", len(strtab), info, 0, index, value, size))
        strtab += name.encode() + b"\0"
    table = b"".join(table)
    # Section names at offsets 1, 7, 15, 23 and 33.
    names = b"\0.text\0.symtab\0.strtab\0.shstrtab\0.gnu_debugdata\0"
    extra = debugdata or b""
    header_size, phdr_size, shdr_size = 64, 56, 64
    phnum = 1 if text else 0
    text_offset = header_size + phdr_size * phnum
    symtab_offset = text_offset + len(code)
    strtab_offset = symtab_offset + len(table)
    names_offset = strtab_offset + len(strtab)
    extra_offset = names_offset + len(names)
    shoff = extra_offset + len(extra)
    sections = [
        (0, 0, 0, 0, 0, 0, 0, 0, 0, 0),
        (1, 1, 6, TEXT_VADDR, text_offset, len(code), 0, 0, 4, 0),
        (7, 2, 0, 0, symtab_offset, len(table), 3, 1, 8, 24),
        (15, 3, 0, 0, strtab_offset, len(strtab), 0, 0, 1, 0),
        (23, 3, 0, 0, names_offset, len(names), 0, 0, 1, 0),
    ]
    if debugdata is not None:
        sections.append((33, 1, 0, 0, extra_offset, len(extra), 0, 0, 1, 0))
    header = (
        b"\x7fELF"
        + bytes([2, 1, 1])
        + bytes(9)
        + struct.pack(
            "<HHIQQQIHHHHHH",
            3,
            183,
            1,
            TEXT_VADDR,
            header_size if text else 0,
            shoff,
            0,
            header_size,
            phdr_size,
            phnum,
            shdr_size,
            len(sections),
            4,
        )
    )
    phdr = (
        struct.pack(
            "<IIQQQQQQ", 1, 5, text_offset, TEXT_VADDR, TEXT_VADDR, len(code), len(code), 0x1000
        )
        if text
        else b""
    )
    return (
        header
        + phdr
        + code
        + table
        + strtab
        + names
        + extra
        + b"".join(struct.pack("<IIQQQQIIQQ", *s) for s in sections)
    )


def words(values: list[int]) -> str:
    return ",".join(f"{value:08x}" for value in values)


class SymbolizeGuestSamplesTests(unittest.TestCase):
    def test_blocks_are_placed_by_their_words_not_their_addresses(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            (root / "libdemo.so").write_bytes(build_elf())
            samples = root / "samples.tsv"
            # Guest addresses carry an arbitrary load bias; the third block's
            # words exist in no file.
            samples.write_text(
                "# guest code samples\tpasses 10\tsamples 10\tguest 10\n"
                f"guest\t6\t0x7f0000010010\t4\t{words(FIRST[4:8])}\t0x7000\n"
                f"guest\t3\t0x7f0000010020\t8\t{words(SECOND)}\t0x8000\n"
                f"guest\t1\t0x400000\t4\t{words([1, 2, 3, 4])}\t0x7000\n"
                "host\t5\tdarwin_idle\n"
            )
            profile = symbolize.read_profile(samples)
            elves = [symbolize.read_elf(path) for path in symbolize.elf_files([root])]
            located = symbolize.locate(profile.blocks, elves, 4)
            self.assertEqual(located[0][1], TEXT_VADDR + 16)
            self.assertEqual(located[1][1], TEXT_VADDR + 32)
            self.assertNotIn(2, located)
            self.assertEqual(symbolize.symbol_for(elves[0], TEXT_VADDR + 16), "first+0x10")
            self.assertEqual(symbolize.symbol_for(elves[0], TEXT_VADDR + 36), "second+0x4")

            output = io.StringIO()
            with (
                contextlib.redirect_stdout(output),
                mock.patch.object(sys, "argv", ["symbolize", str(samples), str(root)]),
            ):
                self.assertEqual(symbolize.main(), 0)
            report = output.getvalue()
            self.assertIn("located in 1 ELF files: 90.0%", report)
            self.assertIn("60.00%  first  [libdemo.so]", report)
            self.assertIn("30.00%  second  [libdemo.so]", report)
            self.assertIn("10.00%  0x400000  [[unmatched]]", report)
            self.assertIn("70.00%  0x7000", report)
            self.assertIn("30.00%  0x8000", report)

            output = io.StringIO()
            with (
                contextlib.redirect_stdout(output),
                mock.patch.object(
                    sys, "argv", ["symbolize", str(samples), str(root), "--thread", "7000"]
                ),
            ):
                self.assertEqual(symbolize.main(), 0)
            report = output.getvalue()
            self.assertIn("guest samples 7,", report)
            self.assertIn("85.71%  first  [libdemo.so]", report)
            self.assertNotIn("second", report)

    def test_baseline_leaves_the_interval_after_it(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            earlier = root / "earlier.tsv"
            later = root / "later.tsv"
            earlier.write_text(
                f"guest\t4\t0x1000\t4\t{words(FIRST[:4])}\t0x7000\n"
                f"guest\t2\t0x1000\t4\t{words(FIRST[:4])}\t0x8000\n"
                "host\t5\tdarwin_idle\n"
            )
            later.write_text(
                f"guest\t9\t0x1000\t4\t{words(FIRST[:4])}\t0x7000\n"
                f"guest\t2\t0x1000\t4\t{words(FIRST[:4])}\t0x8000\n"
                f"guest\t3\t0x2000\t4\t{words(SECOND[:4])}\t0x8000\n"
                "host\t8\tdarwin_idle\n"
            )
            profile = symbolize.subtract(
                symbolize.read_profile(later), symbolize.read_profile(earlier)
            )
            self.assertEqual(
                [(block.count, block.address, block.thread) for block in profile.blocks],
                [(5, 0x1000, 0x7000), (3, 0x2000, 0x8000)],
            )
            self.assertEqual(profile.host, [(3, "darwin_idle")])

    def test_profiles_without_a_thread_column_still_read(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            path = pathlib.Path(directory) / "old.tsv"
            path.write_text(f"guest\t1\t0x1000\t4\t{words(FIRST[:4])}\n")
            self.assertEqual(symbolize.read_profile(path).blocks[0].thread, 0)

    def test_minidebuginfo_names_hidden_functions(self) -> None:
        # A stripped Android library exports only `first`; `second`, a local
        # function, survives only in the xz-compressed .gnu_debugdata ELF.
        inner = build_elf([("second", 0x02, 1, TEXT_VADDR + 32, 32)], text=False)
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            stripped = root / "libstripped.so"
            stripped.write_bytes(
                build_elf(
                    [("first", 0x12, 1, TEXT_VADDR, 32)],
                    debugdata=lzma.compress(inner, format=lzma.FORMAT_XZ),
                )
            )
            elf = symbolize.read_elf(stripped)
            self.assertEqual(symbolize.symbol_for(elf, TEXT_VADDR + 16), "first+0x10")
            self.assertEqual(symbolize.symbol_for(elf, TEXT_VADDR + 36), "second+0x4")
            # A payload that is not xz leaves the exported symbols alone.
            damaged = root / "libdamaged.so"
            damaged.write_bytes(
                build_elf([("first", 0x12, 1, TEXT_VADDR, 32)], debugdata=b"not xz")
            )
            elf = symbolize.read_elf(damaged)
            self.assertEqual(symbolize.symbol_for(elf, TEXT_VADDR + 16), "first+0x10")
            self.assertEqual(symbolize.symbol_for(elf, TEXT_VADDR + 36), f"{TEXT_VADDR + 36:#x}")

    def test_aot_offsets_name_their_library_and_function(self) -> None:
        # One library unit at 4096: the exits its functions share, `first`
        # at 4160 and `second` at 4352, then (from 8192) its entry table of
        # 16-bit entries with one anchor per text page.
        unit, first, second, table = 4096, 4160, 4352, 8192
        anchors, hash_at, slots = 12288, 16384, 16
        blob = bytearray(hash_at + 16 * slots)
        struct.pack_into("<8sIIIIIIII", blob, 0, b"UMLAOT1C", 4, 256, 1,
                         256, 512, hash_at, slots, 0)
        struct.pack_into("96s", blob, 256, b"/system/lib64/libdemo.so")
        struct.pack_into("<QQIIIIQIIII", blob, 256 + 152, TEXT_VADDR,
                         TEXT_VADDR + 64, table, 16, 0, 1, TEXT_VADDR + 64,
                         16, 0, unit, 0)
        anchor = first - 4
        struct.pack_into("<i", blob, anchors, anchor - anchors)
        struct.pack_into("<H", blob, table, (first - anchor) // 4)
        # Every word of `second` has an entry, 16 bytes of native code each.
        for word in range(8):
            struct.pack_into("<H", blob, table + 2 * (8 + word),
                             (second + 16 * word - anchor) // 4)
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            library = root / "system/lib64/libdemo.so"
            library.parent.mkdir(parents=True)
            library.write_bytes(build_elf())
            (root / "blob.bin").write_bytes(blob)
            samples = root / "samples.tsv"
            samples.write_text(
                "# guest code samples\tbucket_ms 100\tstart_unix_ns 7\n"
                f"aot\t4\t{unit + 8:#x}\t0x7000\t3\t0\n"
                f"aot\t3\t{first + 12:#x}\t0x7000\t3\t0\n"
                f"aot\t2\t{second + 48:#x}\t0x7000\t3\t1\n"
                f"aot\t1\t{second + 400:#x}\t0x7000\t3\t1\n")
            output = io.StringIO()
            with contextlib.redirect_stdout(output), mock.patch.object(
                    sys, "argv", ["symbolize", str(samples), str(root),
                                  "--aot-blob", str(root / "blob.bin")]):
                self.assertEqual(symbolize.main(), 0)
            report = output.getvalue()
            self.assertIn("40.00%  [unit exits]  [/system/lib64/libdemo.so]",
                          report)
            self.assertIn("30.00%  first  [/system/lib64/libdemo.so]", report)
            self.assertIn("20.00%  second  [/system/lib64/libdemo.so]",
                          report)
            self.assertIn("10.00%  [after the last entry]", report)
            self.assertIn("100.00%  aot", report)

    def test_origins_narrow_by_window_and_space(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            (root / "libdemo.so").write_bytes(build_elf())
            samples = root / "samples.tsv"
            # Bucket 0 and 1 are the run's first 0.2 s; host work for space
            # 5 and, outside guest code, an idle wait and kernel work.
            samples.write_text(
                "# guest code samples\tbucket_ms 100\tstart_unix_ns 7\n"
                f"guest\t6\t0x1000\t4\t{words(FIRST[:4])}\t0x7000\t5\t0\n"
                f"guest\t2\t0x2000\t4\t{words(SECOND[:4])}\t0x8000\t6\t1\n"
                "origin\t2\ttranslate\t0x7000\t5\t1\n"
                "origin\t9\tkevent\t0x0\t0\t0\n"
                "origin\t3\tkernel_work\t0x0\t0\t1\n")
            report_json = root / "attributed.json"
            output = io.StringIO()
            with contextlib.redirect_stdout(output), mock.patch.object(
                    sys, "argv", ["symbolize", str(samples), str(root),
                                  "--window", "0.1:", "--json",
                                  str(report_json)]):
                self.assertEqual(symbolize.main(), 0)
            report = output.getvalue()
            self.assertIn("guest samples 4,", report)
            self.assertIn("50.00%  second  [libdemo.so]", report)
            self.assertIn("50.00%  translate  [[host]]", report)
            self.assertIn("100.00%  kernel_work", report)
            self.assertNotIn("kevent", report)
            rows = symbolize.json.loads(report_json.read_text())["rows"]
            self.assertIn(["outside", "[host]", "kernel_work", 0, 0, 1, 3],
                          rows)

            output = io.StringIO()
            with contextlib.redirect_stdout(output), mock.patch.object(
                    sys, "argv", ["symbolize", str(samples), str(root),
                                  "--space", "5"]):
                self.assertEqual(symbolize.main(), 0)
            report = output.getvalue()
            self.assertIn("guest samples 8,", report)
            self.assertIn("75.00%  first  [libdemo.so]", report)
            self.assertNotIn("outside guest code", report)

    def test_kernel_samples_are_placed_by_their_words(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            kernel = root / "vmlinux"
            kernel.write_bytes(build_elf())
            # The alias holds the kernel's text at an address of its own.
            alias = 0x6000_0000_0000 - TEXT_VADDR
            places = {f"{alias + TEXT_VADDR + 4:#x}/{words(FIRST[1:8])}",
                      f"{alias + TEXT_VADDR + 36:#x}/{words(SECOND[1:8])}",
                      f"{alias + TEXT_VADDR + 40:#x}/{words(SECOND[2:4])}"}
            names = symbolize.kernel_names(symbolize.read_elf(kernel), places)
            self.assertEqual(sorted(names.values()),
                             ["[kernel] first", "[kernel] second",
                              "[kernel] second"])

    # Samples outside guest code: two idle waits in the kernel's kevent, a
    # lock wait whose PC's frame repeats (its stale link register) and a
    # disk read; frame 2 is kernel code, named by address and words. The
    # tables follow the samples that use them.
    OUTSIDE = (
        "# guest code samples\tbucket_ms 100\tstart_unix_ns 7\tformat 2\t"
        "hz 1000\tchain_frames 8\n"
        "origin\t6\tkevent\t0x0\t0\t0\n"
        "origin\t3\t_ulock_wait\t0x0\t0\t1\n"
        "origin\t1\tpread\t0x0\t0\t2\n"
        "outside\t5\tidle\t0\t0\n"
        "outside\t1\tidle\t1\t0\n"
        "outside\t3\tnone\t2\t1\n"
        "outside\t1\tdisk_read\t3\t2\n"
        "stack\t0\t0,1,2\n"
        "stack\t1\t0,1,3\n"
        "stack\t2\t4,4,5,6\n"
        "stack\t3\t7,8\n"
        "frame\t0\tkevent\n"
        "frame\t1\tuml::runtime::(anonymous namespace)::kernel_kevent\n"
        f"frame\t2\t0x7000/{words(FIRST[:8])}\n"
        "frame\t3\t0x7100\n"
        "frame\t4\t_ulock_wait\n"
        "frame\t5\t_os_unfair_lock_lock_slow\n"
        "frame\t6\tuml::Thing::lock\n"
        "frame\t7\tpread\n"
        "frame\t8\tuml::runtime::(anonymous namespace)::kernel_pread\n")

    def run_main(self, *argv: str) -> str:
        output = io.StringIO()
        with contextlib.redirect_stdout(output), mock.patch.object(
                sys, "argv", ["symbolize", *argv]):
            self.assertEqual(symbolize.main(), 0)
        return output.getvalue()

    def test_outside_samples_carry_their_wait_and_chain(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            samples = root / "samples.tsv"
            samples.write_text(self.OUTSIDE)
            profile = symbolize.read_profile(samples)
            self.assertEqual(profile.field("hz"), 1000)
            self.assertIn(symbolize.Outside(
                3, "none", ("_ulock_wait", "_ulock_wait",
                            "_os_unfair_lock_lock_slow", "uml::Thing::lock"),
                1), profile.outside)

            report_json = root / "attributed.json"
            report = self.run_main(str(samples), str(root), "--json",
                                   str(report_json))
            # The existing outside section is unchanged.
            self.assertIn("60.00%  kevent\n", report)
            self.assertIn("outside guest code by wait, 10 samples, "
                          "0.01 carrier seconds:", report)
            self.assertIn("60.00%      0.01 s  idle", report)
            self.assertIn("30.00%      0.00 s  none", report)
            self.assertIn("10.00%      0.00 s  disk_read", report)
            self.assertIn("60.00%  kevent  [idle 100%]", report)
            self.assertIn("50.00%  uml::runtime::(anonymous namespace)::"
                          "kernel_kevent < 0x7000\n", report)
            self.assertIn("10.00%  uml::runtime::(anonymous namespace)::"
                          "kernel_kevent < 0x7100\n", report)
            self.assertIn("30.00%  _ulock_wait  [none 100%]\n     30.00%  "
                          "_os_unfair_lock_lock_slow < uml::Thing::lock\n",
                          report)
            attributed = symbolize.json.loads(report_json.read_text())
            self.assertEqual(attributed["hz"], 1000)
            self.assertEqual(attributed["waits"],
                             {"idle": 6, "none": 3, "disk_read": 1})
            self.assertIn(["none", ["_ulock_wait", "_os_unfair_lock_lock_slow",
                                    "uml::Thing::lock"], 1, 3],
                          attributed["chains"])
            self.assertEqual(attributed["chain_fields"],
                             ["wait", "frames", "bucket", "count"])

            # --chain-of picks innermost functions, leading underscores
            # aside; --chains bounds the chains shown for each.
            report = self.run_main(str(samples), str(root), "--chain-of",
                                   "__ulock_wait", "--chain-of", "kevent",
                                   "--chains", "1")
            chains = report.partition("by host call chain")[2]
            self.assertIn("_ulock_wait  [none 100%]", chains)
            self.assertIn("kernel_kevent < 0x7000", chains)
            self.assertNotIn("0x7100", chains)
            self.assertNotIn("pread", chains)

            # A window applies to them; a thread or space leaves them out.
            report = self.run_main(str(samples), str(root), "--window", "0.1:")
            self.assertIn("outside guest code by wait, 4 samples", report)
            self.assertIn("75.00%  _ulock_wait", report)
            report = self.run_main(str(samples), str(root), "--space", "5")
            self.assertNotIn("by wait", report)

    def test_cxx_frames_are_shown_without_templates(self) -> None:
        cases = {
            "std::__1::result std::__1::poll_with_backoff[abi:ne1]<void "
            "std::__1::wait<int>(int const&)::'lambda'(), int>":
                "std::__1::poll_with_backoff",
            "uml::runtime::(anonymous namespace)::kernel_kevent":
                "uml::runtime::(anonymous namespace)::kernel_kevent",
            "uml::Table<int>::operator<": "uml::Table::operator<",
            "uml::Pool::operator new": "uml::Pool::operator new",
            "uml::Bar<std::__1::vector<int>>::operator()":
                "uml::Bar::operator()",
            "[kernel] do_idle": "[kernel] do_idle",
            "image (no symbol)": "image (no symbol)",
        }
        for name, shown in cases.items():
            self.assertEqual(symbolize.short_function(name), shown)
        # Instantiations of one template merge like any repeated frame.
        self.assertEqual(symbolize.shown_chain(
            ("_ulock_wait", "void uml::wait<int>", "uml::wait<long>",
             f"0x10/{words(FIRST[:2])}")),
            ("_ulock_wait", "uml::wait", "0x10"))

    def test_baseline_subtracts_outside_samples(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            earlier = root / "earlier.tsv"
            later = root / "later.tsv"
            # The tables number frames and stacks per dump.
            earlier.write_text("frame\t0\tkevent\nstack\t0\t0\n"
                               "outside\t4\tidle\t0\t0\n")
            later.write_text("frame\t0\tpoll\nframe\t1\tkevent\n"
                             "stack\t0\t0\nstack\t1\t1\n"
                             "outside\t6\tidle\t1\t0\n"
                             "outside\t2\tanswer\t0\t0\n")
            profile = symbolize.subtract(symbolize.read_profile(later),
                                         symbolize.read_profile(earlier))
            self.assertEqual(sorted((sample.wait, sample.frames, sample.count)
                                    for sample in profile.outside),
                             [("answer", ("poll",), 2),
                              ("idle", ("kevent",), 2)])

    def test_kernel_frames_of_chains_are_placed_by_their_words(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            kernel = root / "vmlinux"
            kernel.write_bytes(build_elf())
            alias = 0x6000_0000_0000 - TEXT_VADDR
            first = f"{alias + TEXT_VADDR + 4:#x}/{words(FIRST[1:8])}"
            second = f"{alias + TEXT_VADDR + 36:#x}/{words(SECOND[1:8])}"
            samples = root / "samples.tsv"
            samples.write_text(
                "# guest code samples\tbucket_ms 100\tformat 2\n"
                f"frame\t0\tpread\nframe\t1\t{first}\nframe\t2\t{second}\n"
                "stack\t0\t0,1,2\noutside\t2\tdisk_read\t0\t0\n")
            report = self.run_main(str(samples), str(root), "--kernel-elf",
                                   str(kernel))
            self.assertIn("100.00%  pread  [disk_read 100%]\n    100.00%  "
                          "[kernel] first < [kernel] second\n", report)
            # Without the kernel's ELF a frame shows its address alone.
            report = self.run_main(str(samples), str(root))
            self.assertIn(f"{first.partition('/')[0]} < "
                          f"{second.partition('/')[0]}\n", report)

    def test_short_blocks_are_not_guessed(self) -> None:
        block = symbolize.Block(1, 0x1000, 2, tuple(FIRST[:2]))
        with tempfile.TemporaryDirectory() as directory:
            path = pathlib.Path(directory) / "libdemo.so"
            path.write_bytes(build_elf())
            elf = symbolize.read_elf(path)
            self.assertEqual(symbolize.locate([block], [elf], 4), {})


if __name__ == "__main__":
    unittest.main()
