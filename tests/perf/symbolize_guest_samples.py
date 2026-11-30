#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Symbolize a DARWIN_UML_GUEST_SAMPLES profile against guest ELF files.

Each sampled guest block carries the instruction words it was translated
from. Those words are found in the executable segments of the ELF files given
here, which places the block in a library and function without knowing where
the guest loaded it, and without any help from the guest. Pass the program's
executable and its shared libraries (for Android, the APK's lib/ directory and
/system/lib64); directories are searched recursively. Symbols come from each
file's symbol tables and, for Android's stripped libraries, from the
MiniDebugInfo ELF in its .gnu_debugdata section.

Samples taken in ahead-of-time code carry an offset in the AOT framework's
blob; --aot-blob names that blob.bin, whose records give each offset's library
by its guest path (looked up under the directories given, which must then hold
the files at their guest paths, as extract-release-files.py writes them) and
whose entry tables give the function. The guest kernel runs from an alias of
its ELF that no host image holds, so its samples carry the host address and
the instruction words there; --kernel-elf names the kernel's ELF (with its
.symtab), in whose executable segments the words place them.

Samples carry the guest thread pointer (TPIDR_EL0) they ran under, which
separates one busy thread from a pool, the address space (MMU generation)
and the 100 ms interval of the run they fell in. --space, --thread and
--window narrow a report to one process, thread or phase; --json writes the
attributed counts for further analysis. Profiles are cumulative: --baseline
subtracts an earlier dump of the same run to isolate the interval between them.

A sample outside guest code also carries what its carrier waited for (its
platform/host_wait.hpp mark, "none" when unmarked) and its host call chain,
innermost first, named by the sampler (kernel frames by address and words,
which --kernel-elf names as it names kernel samples). The report gives those
samples by wait and, for the most sampled innermost functions or those
--chain-of names, their --chains most frequent callers; a frame repeated
next to itself (a function's stale link register) is shown once.

usage: symbolize_guest_samples.py SAMPLES ELF_OR_DIR... [--top N] [--min-words N]
       [--thread TPIDR] [--space N] [--window START:END] [--aot-blob BLOB]
       [--kernel-elf VMLINUX] [--baseline EARLIER] [--json OUT]
       [--chain-of FUNCTION]... [--chains N]
"""

from __future__ import annotations
# Standalone runners must not leave source-adjacent bytecode caches.
__import__("sys").dont_write_bytecode = True

import argparse
import array
import bisect
import collections
import dataclasses
import json
import lzma
import pathlib
import re
import struct
import sys


@dataclasses.dataclass
class Block:
    count: int
    address: int
    instructions: int
    words: tuple[int, ...]
    thread: int = 0
    space: int = 0
    bucket: int = 0


@dataclasses.dataclass
class Placed:
    """A sample that is not a gadget block: an offset in the AOT blob, or a
    host symbol (with thread and space 0 when the carrier ran no guest code:
    the guest kernel or an idle wait)."""
    count: int
    place: int | str
    thread: int
    space: int
    bucket: int


@dataclasses.dataclass
class Outside:
    """Samples outside guest code: the carrier's wait and its host call
    chain, the sampled PC's frame first and then its callers'."""
    count: int
    wait: str
    frames: tuple[str, ...]
    bucket: int


@dataclasses.dataclass
class Profile:
    header: str
    blocks: list[Block]
    host: list[tuple[int, str]]
    aot: list[Placed] = dataclasses.field(default_factory=list)
    origins: list[Placed] = dataclasses.field(default_factory=list)
    outside: list[Outside] = dataclasses.field(default_factory=list)

    def field(self, name: str, default: int = 0) -> int:
        """A number the header names (bucket_ms, start_unix_ns, ...)."""
        for item in self.header.split("\t"):
            key, _, value = item.partition(" ")
            if key == name and value.lstrip("-").isdigit():
                return int(value)
        return default


def read_profile(path: pathlib.Path) -> Profile:
    header = ""
    blocks: list[Block] = []
    host: list[tuple[int, str]] = []
    aot: list[Placed] = []
    origins: list[Placed] = []
    # The frame and stack tables come in any order relative to the samples
    # that name them.
    frames: dict[int, str] = {}
    stacks: dict[int, tuple[int, ...]] = {}
    outside: list[tuple[int, str, int, int]] = []
    for line in path.read_text(errors="replace").splitlines():
        if line.startswith("# guest code samples"):
            header = line[2:]
            continue
        fields = line.split("\t")
        if fields[0] == "guest" and len(fields) >= 5:
            words = tuple(int(word, 16) for word in fields[4].split(",") if word)
            thread = int(fields[5], 16) if len(fields) >= 6 else 0
            space = int(fields[6]) if len(fields) >= 7 else 0
            bucket = int(fields[7]) if len(fields) >= 8 else 0
            blocks.append(Block(int(fields[1]), int(fields[2], 16),
                                int(fields[3]), words, thread, space, bucket))
        elif fields[0] == "host" and len(fields) >= 3:
            host.append((int(fields[1]), fields[2]))
        elif fields[0] == "aot" and len(fields) >= 6:
            aot.append(Placed(int(fields[1]), int(fields[2], 16),
                              int(fields[3], 16), int(fields[4]),
                              int(fields[5])))
        elif fields[0] == "origin" and len(fields) >= 6:
            origins.append(Placed(int(fields[1]), fields[2], int(fields[3], 16),
                                 int(fields[4]), int(fields[5])))
        elif fields[0] == "frame" and len(fields) >= 3:
            frames[int(fields[1])] = fields[2]
        elif fields[0] == "stack" and len(fields) >= 3:
            stacks[int(fields[1])] = tuple(int(frame) for frame in
                                           fields[2].split(",") if frame)
        elif fields[0] == "outside" and len(fields) >= 5:
            outside.append((int(fields[1]), fields[2], int(fields[3]),
                            int(fields[4])))
    chains = [Outside(count, wait,
                      tuple(frames.get(frame, f"[frame {frame}]")
                            for frame in stacks.get(stack, ())), bucket)
              for count, wait, stack, bucket in outside]
    return Profile(header, blocks, host, aot, origins, chains)


def subtract(profile: Profile, baseline: Profile) -> Profile:
    """The samples taken after baseline was dumped from the same run."""
    def block_key(block: Block) -> tuple:
        return (block.address, block.words, block.thread, block.space,
                block.bucket)

    def placed_key(sample: Placed) -> tuple:
        return (sample.place, sample.thread, sample.space, sample.bucket)

    earlier = collections.Counter()
    for block in baseline.blocks:
        earlier[block_key(block)] += block.count
    blocks = []
    for block in profile.blocks:
        count = block.count - earlier[block_key(block)]
        if count > 0:
            blocks.append(dataclasses.replace(block, count=count))
    earlier_host = collections.Counter()
    for count, name in baseline.host:
        earlier_host[name] += count
    host = [(count - earlier_host[name], name) for count, name in profile.host
            if count > earlier_host[name]]
    host.sort(key=lambda item: -item[0])
    blocks.sort(key=lambda block: -block.count)

    def later(samples: list[Placed], before: list[Placed]) -> list[Placed]:
        counts = collections.Counter()
        for sample in before:
            counts[placed_key(sample)] += sample.count
        return [dataclasses.replace(sample, count=sample.count -
                                    counts[placed_key(sample)])
                for sample in samples
                if sample.count > counts[placed_key(sample)]]

    earlier_outside = collections.Counter()
    for sample in baseline.outside:
        earlier_outside[(sample.wait, sample.frames, sample.bucket)] += \
            sample.count
    outside = []
    for sample in profile.outside:
        count = sample.count - earlier_outside[(sample.wait, sample.frames,
                                                sample.bucket)]
        if count > 0:
            outside.append(dataclasses.replace(sample, count=count))

    return Profile(profile.header, blocks, host,
                   later(profile.aot, baseline.aot),
                   later(profile.origins, baseline.origins), outside)


@dataclasses.dataclass
class Elf:
    path: pathlib.Path
    segments: list[tuple[int, array.array]]  # (virtual address, words)
    starts: list[int]
    symbols: list[tuple[int, int, str]]  # (address, size, name), sorted


def is_elf64(data: bytes) -> bool:
    return (len(data) >= 64 and data[:4] == b"\x7fELF" and data[4] == 2 and
            data[5] == 1)


def elf_sections(data: bytes) -> list[tuple]:
    shoff, = struct.unpack_from("<Q", data, 0x28)
    shentsize, shnum = struct.unpack_from("<HH", data, 0x3A)
    return [struct.unpack_from("<IIQQQQIIQQ", data, shoff + i * shentsize)
            for i in range(shnum)] if shoff else []


def elf_section(data: bytes, wanted: str) -> bytes | None:
    sections = elf_sections(data)
    shstrndx, = struct.unpack_from("<H", data, 0x3E)
    if shstrndx >= len(sections):
        return None
    names = sections[shstrndx][4]
    for section in sections:
        start = names + section[0]
        if data[start:data.find(b"\0", start)].decode(errors="replace") == wanted:
            return data[section[4]:section[4] + section[5]]
    return None


def elf_symbols(data: bytes) -> list[tuple[int, int, str]]:
    symbols = []
    sections = elf_sections(data)
    for kind, link, entsize, offset, size in (
            (s[1], s[6], s[9], s[4], s[5]) for s in sections):
        if kind not in (2, 11) or entsize == 0:  # SHT_SYMTAB, SHT_DYNSYM
            continue
        strings = sections[link]
        base, limit = strings[4], strings[4] + strings[5]
        for at in range(offset, offset + size, entsize):
            name_offset, info, _, section, value, symbol_size = \
                struct.unpack_from("<IBBHQQ", data, at)
            # STT_NOTYPE or STT_FUNC, defined in a section (not SHN_ABS).
            if info & 0xF not in (0, 2) or section in (0, 0xFFF1):
                continue
            end = data.find(b"\0", base + name_offset, limit)
            name = data[base + name_offset:end].decode(errors="replace")
            if name and not name.startswith("$"):  # not a mapping symbol
                symbols.append((value, symbol_size, name))
    return symbols


def read_elf(path: pathlib.Path) -> Elf | None:
    data = path.read_bytes()
    if not is_elf64(data):
        return None
    phoff, = struct.unpack_from("<Q", data, 0x20)
    phentsize, phnum = struct.unpack_from("<HH", data, 0x36)
    segments = []
    for index in range(phnum):
        kind, flags, offset, vaddr, _, filesz = struct.unpack_from(
            "<IIQQQQ", data, phoff + index * phentsize)
        if kind == 1 and flags & 1 and filesz >= 4:  # PT_LOAD, PF_X
            words = array.array("I")
            words.frombytes(data[offset:offset + filesz - filesz % 4])
            segments.append((vaddr, words))
    symbols = elf_symbols(data)
    # Android strips its libraries but keeps the local function symbols in an
    # xz-compressed ELF in .gnu_debugdata (MiniDebugInfo); without them every
    # hidden function reads as a bare address.
    packed = elf_section(data, ".gnu_debugdata")
    if packed:
        try:
            inner = lzma.decompress(packed)
        except lzma.LZMAError:
            inner = b""
        if is_elf64(inner):
            symbols += elf_symbols(inner)
    symbols = sorted(set(symbols))
    return Elf(path, segments, [s[0] for s in symbols], symbols)


def elf_files(arguments: list[pathlib.Path]) -> list[pathlib.Path]:
    found = []
    for argument in arguments:
        candidates = argument.rglob("*") if argument.is_dir() else [argument]
        for candidate in candidates:
            if candidate.is_file() and not candidate.is_symlink():
                with candidate.open("rb") as handle:
                    if handle.read(4) == b"\x7fELF":
                        found.append(candidate)
    return found


def symbol_for(elf: Elf, address: int) -> str:
    index = bisect.bisect_right(elf.starts, address) - 1
    if index >= 0:
        start, size, name = elf.symbols[index]
        if size == 0 or address < start + size:
            return f"{name}+{address - start:#x}"
    return f"{address:#x}"


def locate(blocks: list[Block], elves: list[Elf], minimum: int
           ) -> dict[int, tuple[Elf, int]]:
    """Map block index to (ELF, virtual address) where its words occur."""
    wanted = collections.defaultdict(list)
    for index, block in enumerate(blocks):
        if len(block.words) >= minimum:
            wanted[block.words[0]].append(index)
    located: dict[int, tuple[Elf, int]] = {}
    for elf in elves:
        for vaddr, words in elf.segments:
            for position, word in enumerate(words):
                candidates = wanted.get(word)
                if candidates is None:
                    continue
                for index in candidates:
                    if index in located:
                        continue
                    prefix = blocks[index].words
                    if tuple(words[position:position + len(prefix)]) == prefix:
                        located[index] = (elf, vaddr + 4 * position)
    return located


@dataclasses.dataclass
class AotLibrary:
    path: str
    table_base: int
    table_end: int
    table_offset: int
    table_words: int
    unit_offset: int
    unit_end: int = 0
    # (native blob offset, function name) by native offset, once built.
    functions: list[tuple[int, str]] | None = None
    # The lowest and highest native offset of any guest word, once built.
    bounds: tuple[int, int] | None = None


class AotBlob:
    """The libraries of an AOT blob and the native code of their guest words
    (tools/aot/rewrite.py: build_blob, Library.fill_entry16)."""

    HEADER = "<8sIIIIIIII"
    RECORD_SIZE = 256
    ROW_WORDS = 1024

    def __init__(self, path: pathlib.Path):
        self.data = path.read_bytes()
        magic, _, _, count, records, enter, hash_at, slots, _ = \
            struct.unpack_from(self.HEADER, self.data, 0)
        if not magic.startswith(b"UMLAOT"):
            raise ValueError(f"{path} is not an AOT blob")
        self.enter = enter
        self.libraries: list[AotLibrary] = []
        for index in range(count):
            at = records + self.RECORD_SIZE * index
            name = self.data[at:at + 96].split(b"\0")[0].decode()
            (table_base, table_end, table_offset, table_words, _, _, _, _, _,
             unit_offset, _) = struct.unpack_from("<QQIIIIQIIII", self.data,
                                                  at + 152)
            self.libraries.append(AotLibrary(name, table_base, table_end,
                                             table_offset, table_words,
                                             unit_offset))
        self.libraries.sort(key=lambda library: library.unit_offset)
        for library, following in zip(self.libraries, self.libraries[1:]):
            library.unit_end = following.unit_offset
        if self.libraries:
            self.libraries[-1].unit_end = hash_at
        self.starts = [library.unit_offset for library in self.libraries]

    def library_at(self, offset: int) -> AotLibrary | None:
        index = bisect.bisect_right(self.starts, offset) - 1
        if index >= 0 and offset < self.libraries[index].unit_end:
            return self.libraries[index]
        return None

    def native(self, library: AotLibrary, word: int) -> int | None:
        """The blob offset of a guest word's native code, or None."""
        entry, = struct.unpack_from("<H", self.data,
                                    library.table_offset + 2 * word)
        if entry == 0:
            return None
        anchors = library.table_offset + ((2 * library.table_words + 4095)
                                          & ~4095)
        relative, = struct.unpack_from("<i", self.data,
                                       anchors + 4 * (word // 1024))
        native = anchors + relative + 4 * entry
        if entry == word % self.ROW_WORDS + 1 and self._row_page(
                library, word // self.ROW_WORDS):
            # A page of a wide function reaches its words through a row of
            # branches: follow the word's branch.
            instruction, = struct.unpack_from("<I", self.data, native)
            if instruction & 0xFC000000 == 0x14000000:
                imm = instruction & 0x03FFFFFF
                if imm & 0x02000000:
                    imm -= 1 << 26
                native += 4 * imm
        return native

    def _row_page(self, library: AotLibrary, page: int) -> bool:
        first = page * self.ROW_WORDS
        count = min(self.ROW_WORDS, library.table_words - first)
        entries = array.array("H")
        at = library.table_offset + 2 * first
        entries.frombytes(self.data[at:at + 2 * count])
        return all(entry in (0, index + 1)
                   for index, entry in enumerate(entries))

    def _bounds(self, library: AotLibrary) -> tuple[int, int]:
        if library.bounds is None:
            entries = array.array("H")
            entries.frombytes(self.data[library.table_offset:
                                        library.table_offset +
                                        2 * library.table_words])
            low, high = library.unit_end, library.unit_offset
            for page in range(0, library.table_words, self.ROW_WORDS):
                chunk = entries[page:page + self.ROW_WORDS]
                if not any(chunk):
                    continue
                words = [page + index for index, entry in enumerate(chunk)
                         if entry]
                natives = [self.native(library, word) for word in
                           (words if self._row_page(library,
                                                    page // self.ROW_WORDS)
                            else (words[0], words[-1]))]
                low = min(low, *natives)
                high = max(high, *natives)
            library.bounds = (low, high)
        return library.bounds

    def function_at(self, library: AotLibrary, offset: int,
                    elf: Elf | None) -> str:
        """The guest function whose native code (or out-of-line stubs, which
        follow it) holds a blob offset. A unit opens with the exits its
        functions share and closes with shared thunks and stubs
        (tools/aot/rewrite.py: Library.build_unit)."""
        low, high = self._bounds(library)
        if offset < low:
            return "[unit exits]"
        if offset > high:
            return "[after the last entry]"
        if elf is None:
            return "[no ELF]"
        if library.functions is None:
            functions = []
            for address, size, name in elf.symbols:
                if not library.table_base <= address < library.table_end:
                    continue
                first = (address - library.table_base) // 4
                last = min(first + max(size // 4, 1),
                           (library.table_end - library.table_base) // 4)
                for word in range(first, min(last, first + 64)):
                    native = self.native(library, word)
                    if native is not None:
                        functions.append((native, name))
                        break
            functions.sort()
            library.functions = functions
        index = bisect.bisect_right(library.functions, (offset, "\uffff")) - 1
        if index < 0:
            return "[no symbol]"
        return library.functions[index][1]


@dataclasses.dataclass(frozen=True)
class Attribution:
    """Where samples went: the kind of code (gadgets, aot, host work for the
    thread, or outside guest code), the library, the function, and the
    origin."""
    kind: str
    library: str
    function: str
    thread: int
    space: int
    bucket: int


def kernel_names(elf: Elf, places: set[str]) -> dict[str, str]:
    """Kernel function names for samples outside any host image, which carry
    the host address and the instruction words there ("ADDRESS/W0,W1,..."):
    the words of the most frequent places are found in the ELF's executable
    segments, the offset most of them agree on maps every address."""
    segments = sorted((vaddr, words.tobytes()) for vaddr, words in elf.segments)
    parsed = {}
    for place in places:
        address, _, words = place.partition("/")
        parsed[place] = (int(address, 16),
                         bytes.fromhex("".join(
                             word[6:8] + word[4:6] + word[2:4] + word[0:2]
                             for word in words.split(",") if word)))
    offsets: collections.Counter[int] = collections.Counter()
    for address, pattern in parsed.values():
        if len(pattern) < 16:
            continue
        found = []
        for vaddr, text in segments:
            at = text.find(pattern)
            while at >= 0 and len(found) < 2:
                if at % 4 == 0:
                    found.append(vaddr + at)
                at = text.find(pattern, at + 1)
        if len(found) == 1:  # a unique placement only
            offsets[address - found[0]] += 1
        if sum(offsets.values()) >= 64:
            break
    if not offsets:
        return {}
    offset, _ = offsets.most_common(1)[0]
    starts = [vaddr for vaddr, _ in segments]
    names = {}
    for place, (address, _) in parsed.items():
        vaddr = address - offset
        index = bisect.bisect_right(starts, vaddr) - 1
        if index >= 0 and vaddr < segments[index][0] + len(segments[index][1]):
            names[place] = "[kernel] " + symbol_for(elf, vaddr).split("+")[0]
    return names


OPERATOR_CHARACTERS = "<>=!+-*/%&|^~[],"
ABI_TAG = re.compile(r"\[abi:[^\]]*\]")


def short_function(name: str) -> str:
    """A demangled C++ function name (the sampler drops its parameters)
    without its template arguments, ABI tags and return type."""
    # C names, kernel frames ("[kernel] do_idle") and the like stay whole.
    if name.startswith("[") or ("::" not in name and "<" not in name):
        return name
    kept: list[str] = []
    depth = 0
    at = 0
    while at < len(name):
        if name.startswith("operator", at):
            # An operator's own characters are not brackets.
            end = at + 8
            if name.startswith("()", end):
                end += 2
            else:
                while end < len(name) and name[end] in OPERATOR_CHARACTERS:
                    end += 1
            if depth == 0:
                kept.append(name[at:end])
            at = end
            continue
        if name[at] == "<":
            depth += 1
        elif name[at] == ">":
            depth = max(0, depth - 1)
        elif depth == 0:
            kept.append(name[at])
        at += 1
    text = ABI_TAG.sub("", "".join(kept))
    # The return type ends at the last space outside parentheses ("(anonymous
    # namespace)") that does not follow "operator" ("operator new").
    parentheses = 0
    cut = 0
    for at, character in enumerate(text):
        if character == "(":
            parentheses += 1
        elif character == ")":
            parentheses = max(0, parentheses - 1)
        elif character == " " and parentheses == 0 and \
                not text[:at].endswith("operator"):
            cut = at + 1
    return text[cut:] or name


def shown_chain(frames: tuple[str, ...]) -> tuple[str, ...]:
    """A call chain as the report shows it: an unnamed address without its
    instruction words, a C++ name without templates and return type, and a
    frame that repeats the one before it once."""
    shown: list[str] = []
    for frame in frames:
        name = frame.partition("/")[0] if frame.startswith("0x") else \
            short_function(frame)
        if not shown or shown[-1] != name:
            shown.append(name)
    return tuple(shown)


def bare_name(name: str) -> str:
    return name.lstrip("_")


def report_outside(samples: list[Outside], top: int, chains: int,
                   chain_of: list[str], hz: int) -> None:
    """Outside-guest samples by wait and by host call chain."""
    total = sum(sample.count for sample in samples) or 1
    seconds = f", {total / hz:.2f} carrier seconds" if hz else ""
    by_wait: collections.Counter[str] = collections.Counter()
    by_chain: collections.Counter[tuple[str, ...]] = collections.Counter()
    waits_of: dict[str, collections.Counter[str]] = \
        collections.defaultdict(collections.Counter)
    for sample in samples:
        by_wait[sample.wait] += sample.count
        chain = shown_chain(sample.frames) or ("[no frames]",)
        by_chain[chain] += sample.count
        waits_of[chain[0]][sample.wait] += sample.count
    print(f"\noutside guest code by wait, {total} samples{seconds}:")
    for wait, count in by_wait.most_common():
        time = f"  {count / hz:8.2f} s" if hz else ""
        print(f"  {100 * count / total:6.2f}%{time}  {wait}")
    by_innermost: collections.Counter[str] = collections.Counter()
    for chain, count in by_chain.items():
        by_innermost[chain[0]] += count
    if chain_of:
        wanted = {bare_name(name) for name in chain_of}
        innermost = [name for name, _ in by_innermost.most_common()
                     if bare_name(name) in wanted]
    else:
        innermost = [name for name, _ in by_innermost.most_common(top)]
    print("\noutside guest code by host call chain (innermost first):")
    for name in innermost:
        mix = ", ".join(f"{wait} {100 * count / by_innermost[name]:.0f}%"
                        for wait, count in waits_of[name].most_common())
        print(f"  {100 * by_innermost[name] / total:6.2f}%  {name}  [{mix}]")
        callers = collections.Counter({chain[1:]: count
                                       for chain, count in by_chain.items()
                                       if chain[0] == name})
        for chain, count in callers.most_common(chains):
            print(f"    {100 * count / total:6.2f}%  "
                  f"{' < '.join(chain) or '[no callers]'}")


def guest_path_index(arguments: list[pathlib.Path], elves: list[Elf]
                     ) -> dict[str, Elf]:
    """Each ELF by its path below the directory it was found in, as a guest
    path (/system/lib64/libc.so), and by its file name."""
    index: dict[str, Elf] = {}
    roots = [argument.resolve() for argument in arguments if argument.is_dir()]
    for elf in elves:
        resolved = elf.path.resolve()
        for root in roots:
            if resolved.is_relative_to(root):
                index["/" + resolved.relative_to(root).as_posix()] = elf
        index.setdefault(elf.path.name, elf)
    return index


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("samples", type=pathlib.Path)
    parser.add_argument("elves", type=pathlib.Path, nargs="+")
    parser.add_argument("--top", type=int, default=30)
    parser.add_argument("--min-words", type=int, default=4)
    parser.add_argument("--thread", type=lambda value: int(value, 16),
                        help="only samples run under this TPIDR_EL0")
    parser.add_argument("--space", type=int,
                        help="only samples of this address space")
    parser.add_argument("--window", metavar="START:END",
                        help="only samples taken between these seconds of the "
                        "run (either may be empty)")
    parser.add_argument("--aot-blob", type=pathlib.Path,
                        help="the blob.bin of the AOT framework the run used")
    parser.add_argument("--kernel-elf", type=pathlib.Path,
                        help="the guest kernel ELF the run used")
    parser.add_argument("--baseline", type=pathlib.Path,
                        help="an earlier dump of the same run to subtract")
    parser.add_argument("--json", type=pathlib.Path,
                        help="write the attributed counts here")
    parser.add_argument("--chain-of", action="append", default=[],
                        metavar="FUNCTION",
                        help="show the call chains of samples outside guest "
                        "code whose innermost frame is FUNCTION (repeatable; "
                        "default: the most sampled ones)")
    parser.add_argument("--chains", type=int, default=5,
                        help="call chains shown per innermost function")
    arguments = parser.parse_args()

    profile = read_profile(arguments.samples)
    if arguments.baseline is not None:
        profile = subtract(profile, read_profile(arguments.baseline))
    bucket_ms = profile.field("bucket_ms", 100)
    low, high = 0.0, float("inf")
    if arguments.window:
        start, _, end = arguments.window.partition(":")
        low = float(start) if start else low
        high = float(end) if end else high

    def wanted(thread: int, space: int, bucket: int) -> bool:
        seconds = bucket * bucket_ms / 1000
        return ((arguments.thread is None or thread == arguments.thread) and
                (arguments.space is None or space == arguments.space) and
                low <= seconds < high)

    by_thread: collections.Counter[int] = collections.Counter()
    for block in profile.blocks:
        by_thread[block.thread] += block.count
    for sample in profile.aot:
        by_thread[sample.thread] += sample.count
    all_threads = sum(by_thread.values()) or 1
    profile.blocks = [block for block in profile.blocks
                      if wanted(block.thread, block.space, block.bucket)]
    aot_samples = [sample for sample in profile.aot
                   if wanted(sample.thread, sample.space, sample.bucket)]
    host_samples = [sample for sample in profile.origins if sample.space and
                    wanted(sample.thread, sample.space, sample.bucket)]
    # Samples outside guest code have no thread or space; a window still
    # applies to them, and a --thread or --space report leaves them out.
    outside_samples = [sample for sample in profile.origins
                       if not sample.space and arguments.thread is None and
                       arguments.space is None and wanted(0, 0, sample.bucket)]
    chain_samples = [sample for sample in profile.outside
                     if arguments.thread is None and arguments.space is None
                     and wanted(0, 0, sample.bucket)]
    elves = [elf for elf in map(read_elf, elf_files(arguments.elves)) if elf]
    located = locate(profile.blocks, elves, arguments.min_words)
    if arguments.kernel_elf is not None:
        kernel = read_elf(arguments.kernel_elf)
        if kernel is None:
            parser.error(f"{arguments.kernel_elf} is not a 64-bit ELF")
        raw = {sample.place for sample in profile.origins
               if str(sample.place).startswith("0x")}
        raw |= {frame for sample in profile.outside for frame in sample.frames
                if frame.startswith("0x")}
        names = kernel_names(kernel, raw)
        for sample in profile.origins:
            if sample.place in names:
                sample.place = names[sample.place]
        for sample in profile.outside:
            sample.frames = tuple(names.get(frame, frame)
                                  for frame in sample.frames)

    counts: collections.Counter[Attribution] = collections.Counter()
    for index, block in enumerate(profile.blocks):
        if index in located:
            elf, address = located[index]
            library = elf.path.name
            name = symbol_for(elf, address).split("+")[0]
        else:
            library, name = "[unmatched]", f"{block.address:#x}"
        counts[Attribution("gadgets", library, name, block.thread,
                           block.space, block.bucket)] += block.count
    if aot_samples:
        if arguments.aot_blob is None:
            parser.error("the profile has AOT samples: name the run's blob "
                         "with --aot-blob")
        blob = AotBlob(arguments.aot_blob)
        by_path = guest_path_index(arguments.elves, elves)
        places: dict[int, tuple[str, str]] = {}
        for sample in aot_samples:
            if sample.place not in places:
                library = blob.library_at(sample.place)
                if library is None:
                    where = ("[entry]", "[entry]") \
                        if sample.place < (blob.starts or [0])[0] \
                        else ("[outside units]", "[outside units]")
                else:
                    elf = by_path.get(library.path) or by_path.get(
                        library.path.rpartition("/")[2])
                    where = (library.path,
                             blob.function_at(library, sample.place, elf))
                places[sample.place] = where
            library_name, name = places[sample.place]
            counts[Attribution("aot", library_name, name, sample.thread,
                               sample.space, sample.bucket)] += sample.count
    for sample in host_samples:
        counts[Attribution("host", "[host]", str(sample.place), sample.thread,
                           sample.space, sample.bucket)] += sample.count
    outside: collections.Counter[Attribution] = collections.Counter()
    for sample in outside_samples:
        outside[Attribution("outside", "[host]", str(sample.place), 0, 0,
                            sample.bucket)] += sample.count

    total = sum(counts.values()) or 1
    by_kind: collections.Counter[str] = collections.Counter()
    by_library: collections.Counter[tuple[str, str]] = collections.Counter()
    by_symbol: collections.Counter[tuple[str, str]] = collections.Counter()
    by_space: collections.Counter[int] = collections.Counter()
    space_libraries: dict[int, collections.Counter[str]] = \
        collections.defaultdict(collections.Counter)
    for attribution, count in counts.items():
        by_kind[attribution.kind] += count
        by_library[(attribution.library, attribution.kind)] += count
        by_symbol[(attribution.library, attribution.function)] += count
        by_space[attribution.space] += count
        if attribution.kind != "host":
            space_libraries[attribution.space][attribution.library] += count
    unmatched = sum(count for (library, _), count in by_library.items()
                    if library == "[unmatched]")

    print(f"{profile.header}")
    print(f"guest samples {total}, located in {len(elves)} ELF files: "
          f"{100 * (total - unmatched) / total:.1f}%")
    print("\nby kind:")
    for kind, count in by_kind.most_common():
        print(f"  {100 * count / total:6.2f}%  {kind}")
    print("\nby guest thread (TPIDR_EL0), whole run:")
    for thread, count in by_thread.most_common(arguments.top):
        print(f"  {100 * count / all_threads:6.2f}%  {thread:#x}")
    print("\nby address space (top libraries):")
    for space, count in by_space.most_common(arguments.top):
        top = ", ".join(library.rpartition("/")[2] for library, _ in
                        space_libraries[space].most_common(3))
        print(f"  {100 * count / total:6.2f}%  {space}  {top}")
    print("\nby library:")
    for (library, kind), count in by_library.most_common(arguments.top):
        print(f"  {100 * count / total:6.2f}%  {library}  ({kind})")
    print("\nby function:")
    for (library, name), count in by_symbol.most_common(arguments.top):
        print(f"  {100 * count / total:6.2f}%  {name}  [{library}]")
    if outside:
        outside_total = sum(outside.values())
        print(f"\noutside guest code (guest kernel and idle carriers), "
              f"{outside_total} samples:")
        by_name: collections.Counter[str] = collections.Counter()
        for attribution, count in outside.items():
            by_name[attribution.function] += count
        for name, count in by_name.most_common(arguments.top):
            print(f"  {100 * count / outside_total:6.2f}%  {name}")
    else:
        host_total = sum(count for count, _ in profile.host) or 1
        print(f"\nhost samples {host_total}:")
        for count, name in profile.host[:arguments.top]:
            print(f"  {100 * count / host_total:6.2f}%  {name}")
    if chain_samples:
        report_outside(chain_samples, min(arguments.top, 8), arguments.chains,
                       arguments.chain_of, profile.field("hz"))
    if arguments.json is not None:
        waits: collections.Counter[str] = collections.Counter()
        chains: collections.Counter[tuple] = collections.Counter()
        for sample in chain_samples:
            waits[sample.wait] += sample.count
            chains[(sample.wait, shown_chain(sample.frames),
                    sample.bucket)] += sample.count
        arguments.json.write_text(json.dumps({
            "header": profile.header,
            "bucket_ms": bucket_ms,
            "start_unix_ns": profile.field("start_unix_ns"),
            "fields": ["kind", "library", "function", "thread", "space",
                       "bucket", "count"],
            "rows": [[a.kind, a.library, a.function, a.thread, a.space,
                      a.bucket, count]
                     for a, count in (counts + outside).items()],
            "hz": profile.field("hz"),
            "waits": dict(waits.most_common()),
            "chain_fields": ["wait", "frames", "bucket", "count"],
            "chains": [[wait, list(frames), bucket, count]
                       for (wait, frames, bucket), count in chains.items()],
        }) + "\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
