#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Lift A64 code of the guest's ELF files to a unit pack, C++ that the gadget
executor runs in place of streams (README.md).

usage: lift_a64.py [--counted] OUT.cpp MODULE=ELF@RANGE[,RANGE...] ...

A RANGE is START:END, or sym:PREFIX for every function of the ELF's symbol
table whose name starts with PREFIX.

Each range is lifted from its START, following direct branches inside it; an
instruction the lifter lacks ends its block, which then leaves with pc at it.
The output includes uml_units.h, holds every page that has a block, whole,
and registers the pack from a constructor. --counted makes every block count
the instructions it retires, which the lockstep checker needs.
"""

import bisect
import re
import struct
import subprocess
import sys

MASK64 = (1 << 64) - 1


# ---------------------------------------------------------------- ELF


def read_elf_text(path):
    data = open(path, "rb").read()
    assert data[:4] == b"\x7fELF" and data[4] == 2, "64-bit ELF expected"
    phoff = struct.unpack_from("<Q", data, 0x20)[0]
    phentsize, phnum = struct.unpack_from("<HH", data, 0x36)
    segments = []
    for i in range(phnum):
        p_type, p_flags, p_offset, p_vaddr, _, p_filesz = struct.unpack_from(
            "<IIQQQQ", data, phoff + i * phentsize)
        if p_type == 1 and p_flags & 1:
            segments.append((p_vaddr, data[p_offset:p_offset + p_filesz], p_offset))
    return segments, data


def function_symbols(data, prefix):
    """(name, start, end) of every defined function whose name starts with
    `prefix`, from the ELF's .symtab."""
    shoff = struct.unpack_from("<Q", data, 0x28)[0]
    shentsize, shnum = struct.unpack_from("<HH", data, 0x3a)
    sections = [struct.unpack_from("<IIQQQQIIQQ", data, shoff + i * shentsize) for i in range(shnum)]
    out = []
    for s in sections:
        if s[1] != 2:  # SHT_SYMTAB
            continue
        strtab = sections[s[6]]
        for i in range(s[5] // 24):
            st_name, st_info, _, st_shndx, st_value, st_size = struct.unpack_from(
                "<IBBHQQ", data, s[4] + i * 24)
            if st_info & 0xf != 2 or st_shndx == 0 or st_size == 0:
                continue
            name_start = strtab[4] + st_name
            name = data[name_start:data.index(b"\0", name_start)].decode()
            if name.startswith(prefix):
                out.append((name, st_value, st_value + st_size))
    return sorted(out, key=lambda x: x[1])


def page_bytes(segments, data, page):
    """The guest page at module offset `page` as the loader maps it: whole
    file pages, zero past the end of the file."""
    for vaddr, blob, offset in segments:
        if vaddr - (vaddr & 0xfff) <= page < vaddr + len(blob):
            start = page - vaddr + offset
            chunk = data[start:start + 4096]
            return chunk + bytes(4096 - len(chunk))
    return None


def page_digest(page):
    """The SHA-256 a pack keeps for a page; uml_unit_page_digest computes the same."""
    import hashlib
    return hashlib.sha256(page).digest()


def word_at(segments, address):
    for vaddr, blob, _ in segments:
        if vaddr <= address and address + 4 <= vaddr + len(blob):
            return struct.unpack_from("<I", blob, address - vaddr)[0]
    return None


# ---------------------------------------------------------------- helpers


def bits(w, hi, lo):
    return (w >> lo) & ((1 << (hi - lo + 1)) - 1)


def sext(v, n):
    return v - (1 << n) if v & (1 << (n - 1)) else v


def ones(n):
    return (1 << n) - 1


def ror(v, s, w):
    s %= w
    return ((v >> s) | (v << (w - s))) & ones(w)


def decode_bit_masks(n, imms, immr, w):
    length = (n << 6 | (~imms & 0x3f)).bit_length() - 1
    if length < 1:
        return None
    levels = ones(length)
    s = imms & levels
    r = immr & levels
    if s == levels:
        return None
    esize = 1 << length
    welem = ones(s + 1)
    elem = ror(welem, r, esize)
    out = 0
    for i in range(w // esize):
        out |= elem << (i * esize)
    return out & ones(w)


CONDS = {
    0: "Z", 1: "!Z", 2: "C", 3: "!C", 4: "N", 5: "!N", 6: "V", 7: "!V",
    8: "(C && !Z)", 9: "!(C && !Z)", 10: "(N == V)", 11: "(N != V)",
    12: "(!Z && N == V)", 13: "!(!Z && N == V)", 14: "1", 15: "1",
}


class Unsupported(Exception):
    pass


# ---------------------------------------------------------------- emitter

# The guest registers that every block takes and passes on as arguments, so
# that they stay in host registers along a chain of blocks (uml_units.h
# UML_UNIT_PARAMS, in the same order). The others live in CpuState.
PINNED_X = (0, 1, 8, 9, 10, 19, 20, 21, 22, 23, 30, 2, 24)
# x2 and x24 follow the exit word, in the two argument registers left (x9 and
# x10): pinning more leaves LLVM too few registers of its own.
PINNED = tuple(f"X{n}" for n in PINNED_X[:11]) + ("SP",)
PINNED_LATE = tuple(f"X{n}" for n in PINNED_X[11:])
PARAMS = "UML_UNIT_PARAMS"
MODULE_OFFSET = re.compile(r"base \+ (0x[0-9a-f]+)ULL")
SLOW_TYPES = re.compile(r"u?int(8|16|32|64)_t")
# The access sizes the asm stubs take (unit_stubs.S); others call the runtime.
# A flag store, with the blocks it goes to (Block.writeback).
FLAGS_STORE = re.compile(r"/\*NZCV ([0-9a-f,*-]+)\*/ ([^\n]*)")
STUB_SIZES = (1, 2, 4, 8, 16)

# The stack window: a block's accesses at a constant offset from the SP it
# was entered with, all in one guest page, which it checks once on entry and
# then makes as plain host accesses. A window wider than this would cross a
# page too often, so accesses beyond it are probed one by one.
STACK_WINDOW_BYTES = 256
# A statement that gives a temporary or SP a value, and the values a stack
# offset is followed through: SP or a temporary, plus or minus a constant.
DEFINITION = re.compile(r"(?:uint64_t )?(t\d+|SP) = (.+);")
STACK_TERM = re.compile(r"\(?(t\d+|SP)(?: ([-+]) (?:\(uint64_t\))?(0x[0-9a-f]+)(?:ULL)?)?\)?")
ASSIGNED = re.compile(r"(?<![\w.>])(t\d+|SP)\s*(?:[-+*/%&|^]|<<|>>)?=(?!=)|&\s*(t\d+)\b")
ASM_OUTPUT = re.compile(r"\"[+=]&?\w\"\((t\d+)\)")
STRING = re.compile(r'"(?:[^"\\]|\\.)*"')
CONDITIONAL = re.compile(r"(if|else|for|while)\b")


class Lines(list):
    """A block's statements, which tell it where its stack offsets stand."""

    def __init__(self, block):
        super().__init__()
        self.block = block

    def append(self, line):
        self.block.track(line)
        super().append(line)

    def extend(self, lines):
        for line in lines:
            self.append(line)

    def __iadd__(self, lines):
        self.extend(lines)
        return self


def passing(base_expr="base", aux="aux"):
    """The arguments a block passes on: what it was given, as it stands."""
    return f"c, tlb, {base_expr}, budget, " + ", ".join(PINNED + (aux,) + PINNED_LATE)


def check_interface():
    """PINNED must name the registers uml_units.h passes, in its order."""
    import os
    header = os.path.join(os.path.dirname(os.path.abspath(__file__)), "uml_units.h")
    text = open(header).read()
    m = re.search(r"#define UML_UNIT_ARGS ((?:[^\n]*\\\n)*[^\n]*)", text)
    args = [a.strip() for a in m.group(1).replace("\\\n", " ").split(",")] if m else []
    if args != [a.strip() for a in passing().split(",")]:
        raise SystemExit(f"lift_a64.py: PINNED does not match UML_UNIT_ARGS of {header}")


check_interface()


class Block:
    """Code of one block, with the state it touches."""

    def __init__(self, lifter, start):
        self.lifter = lifter
        self.start = start
        # What each temporary, and SP, holds as an offset from the SP the
        # block was entered with, where it is known; the window's accesses
        # as (offset, size, store); the nesting of the statement emitted next.
        self.stack = {"SP": 0}
        self.window = []
        self.depth = 0
        self.conditional = False
        self.lines = Lines(self)
        self.loaded = set()    # unpinned registers read before written: loaded at entry
        self.touched = set()   # unpinned registers with a local
        self.dirty = set()     # unpinned registers written
        self.flags_loaded = self.flags_dirty = False
        self.flag_exits = set()  # where the flags it stores go (writeback)
        self.flag_events = []    # "read", "write" and "fault", in order
        self.count = 0         # instructions completed so far
        self.tmp = 0
        self.uses_fp = False   # touches a vector register
        self.uses_fp_environment = False  # runs a floating-point or SIMD instruction
        self.has_fault = False  # an access may fault: the block has one fault exit
        self.slow = []         # (label, lines) of each slow path's fault
        self.targets = set()   # module offsets of the blocks it tail-calls

    # -- registers

    def rx(self, n, sf, sp=False):
        if n == 31:
            if not sp:
                return "0ULL" if sf else "0U"
            return "SP" if sf else "(uint32_t)SP"
        if n not in PINNED_X:
            if n not in self.dirty:
                self.loaded.add(n)
            self.touched.add(n)
        return f"X{n}" if sf else f"(uint32_t)X{n}"

    def wx(self, n, sf, expr, sp=False):
        value = expr if sf else f"(uint64_t)(uint32_t)({expr})"
        if n == 31:
            if sp:
                self.lines.append(f"SP = {value};")
            return
        if n not in PINNED_X:
            self.touched.add(n)
            self.dirty.add(n)
        self.lines.append(f"X{n} = {value};")

    def flags_read(self):
        if not self.flags_dirty:
            self.flags_loaded = True
        self.flag_events.append("read")

    def fault_flags(self):
        """Where the flags the fault exit stores go: nowhere ("-") if after
        every access that may fault the block writes them before it reads
        them, else wherever the block passes them on, or "*" if it reads
        them after one."""
        exits = False
        for i, event in enumerate(self.flag_events):
            if event != "fault":
                continue
            following = next((e for e in self.flag_events[i + 1:] if e != "fault"), None)
            if following == "read":
                return "*"
            exits = exits or following is None
        if not exits:
            return "-"
        if "*" in self.flag_exits:
            return "*"
        return ",".join(sorted({t for key in self.flag_exits for t in key.split(",")}))

    # -- the stack window

    def track(self, line):
        """Follows stack offsets through one emitted statement. A value
        assigned under a condition, or in any form but SP or a temporary
        plus or minus a constant, is unknown from there on."""
        text = line.strip()
        quoted = '"' in text
        if quoted:
            text = STRING.sub('""', text)
        nested = self.depth > 0 or self.conditional
        self.depth += text.count("{") - text.count("}")
        self.conditional = text.startswith(("if", "else", "for", "while")) and \
            CONDITIONAL.match(text) is not None and not text.endswith((";", "{", "}"))
        m = DEFINITION.fullmatch(text) if text.startswith(("uint64_t t", "SP =")) else None
        # Only a definition, or a statement that names what is followed,
        # can change it.
        if m is None and not any(name in text for name in self.stack):
            return
        names = {a or b for a, b in ASSIGNED.findall(text)}
        if quoted:
            names |= set(ASM_OUTPUT.findall(line))
        if not names:
            return
        value = self.stack_offset(m.group(2)) if m and names == {m.group(1)} and not nested else None
        for name in names:
            if value is None:
                self.stack.pop(name, None)
            else:
                self.stack[name] = value

    def stack_offset(self, expr):
        """The offset from the entry SP that `expr` holds, or None."""
        m = STACK_TERM.fullmatch(expr.strip())
        if not m or m.group(1) not in self.stack:
            return None
        value = self.stack[m.group(1)]
        if m.group(2):
            k = int(m.group(3), 16)
            k = k - (1 << 64) if k >> 63 else k
            value = value + k if m.group(2) == "+" else value - k
        return value if abs(value) < 1 << 20 else None

    def stack_host(self, address_expr, size, store):
        """The host address of an access at `address_expr` that the stack
        window can hold, or None."""
        offset = self.stack_offset(address_expr)
        if offset is None:
            return None
        spans = [o for o, _, _ in self.window] + [offset]
        ends = [o + n for o, n, _ in self.window] + [offset + size]
        if max(ends) - min(spans) > STACK_WINDOW_BYTES:
            return None
        self.window.append((offset, size, store))
        return f"(SPH + {offset & MASK64:#x}ULL)"

    def stack_check(self):
        """The window's check on entry: every byte of it in one page the TLB
        holds, writable if the block stores to it; else the block leaves
        before its first instruction, which the streams then run."""
        if not self.window:
            return []
        lo = min(o for o, _, _ in self.window)
        hi = max(o + n for o, n, _ in self.window)
        kind = "write" if any(store for _, _, store in self.window) else "read"
        return [
            f"uint64_t SPA = UML_UNIT_ADDR(SP + {lo & MASK64:#x}ULL);",
            "const uml_unit_tlb_entry *SPE = &tlb[(SPA >> UML_UNIT_PAGE_SHIFT) & UML_UNIT_TLB_MASK];",
            f"if (UML_UNLIKELY(SPE->{kind}_page != ((SPA + {hi - lo - 1:#x}ULL) >> UML_UNIT_PAGE_SHIFT)))",
            f"\t__attribute__((musttail)) return uml_unit_leave_continue_at({passing(aux=f'{self.start:#x}ULL')});",
            f"uint64_t SPH = SPA - {lo & MASK64:#x}ULL + SPE->{kind}_delta;",
        ]

    def set_flags(self, n, z, c, v):
        self.flags_dirty = True
        self.flag_events.append("write")
        self.lines.append(f"N = {n}; Z = {z}; C = {c}; V = {v};")

    def temp(self):
        self.tmp += 1
        return f"t{self.tmp}"

    # -- exits

    def writeback(self, flags_to="*"):
        """What CpuState must hold before the block passes on: the unpinned
        registers and the flags it wrote. The pinned ones travel along. The
        flags' store names where they go, the module offsets of the blocks
        that run next or "*", so Lifter.resolve_flags can drop it where no
        block reads them."""
        out = [f"s->x[{r}] = X{r};" for r in sorted(self.dirty)]
        # Every exit counts, also a block's that leaves the flags alone:
        # the flags it was given go on there.
        self.flag_exits.add(flags_to)
        if self.flags_dirty:
            out.append(f"/*NZCV {flags_to}*/ s->nzcv = (N << 31) | (Z << 30) | (C << 29) | (V << 28);")
        return out

    def counted(self, n):
        return [f"c->retired += {n};"] if self.lifter.counted else []

    def leave(self, pc_expr, reason, retired):
        """Leaves through a shared exit, which stores the pinned registers:
        a module offset rides in aux, as does an absolute PC."""
        stub = {"UML_UNIT_CONTINUE": "uml_unit_leave_continue",
                "UML_UNIT_SYSCALL": "uml_unit_leave_syscall"}[reason]
        lines = self.writeback() + self.counted(retired)
        m = MODULE_OFFSET.fullmatch(pc_expr.strip())
        if m:
            return lines + [f"__attribute__((musttail)) return {stub}_at({passing(aux=m.group(1) + 'ULL')});"]
        return lines + [f"__attribute__((musttail)) return {stub}({passing(aux=pc_expr)});"]

    def fault(self, pc_off):
        """The lines that leave through the block's one fault exit, which
        writes back every register the block writes: they all hold their
        entry values until the block assigns them."""
        self.has_fault = True
        self.flag_events.append("fault")
        count = f" fault_count = {self.count};" if self.lifter.counted else ""
        return [f"{{ fault_pc = {pc_off:#x}ULL;{count} goto fault; }}"]

    def due(self):
        """The test a back edge or an indirect transfer makes: whether the
        unit must leave for the executor."""
        if self.lifter.counted:
            return "UML_UNLIKELY(c->retired >= c->budget)"
        return "UML_UNLIKELY(--budget <= 0)"

    def goto(self, target, backward_check=True, returns_to=None):
        """Lines that continue at module offset `target` after the current
        instruction (counted in self.count); a call's `returns_to` also
        receives the flags its callee leaves alone."""
        flags_to = f"{target:x}" + (f",{returns_to:x}" if returns_to is not None else "")
        lines = self.writeback(flags_to) + self.counted(self.count)
        if backward_check and target <= self.start:
            lines += [f"if ({self.due()})",
                      f"\t__attribute__((musttail)) return uml_unit_leave_continue_at({passing(aux=f'{target:#x}ULL')});"]
        if target in self.lifter.blocks:
            self.targets.add(target)
            return lines + [f"__attribute__((musttail)) return {self.lifter.name(target)}({passing()});"]
        return lines + [f"__attribute__((musttail)) return uml_unit_leave_continue_at({passing(aux=f'{target:#x}ULL')});"]

    def indirect(self, t):
        """A BR, BLR or RET to the guest PC in `t`: on to the block that
        begins there, if any, else out to the executor, through the pack
        file's one dispatch (uml_units.h). A counted pack checks its budget
        here."""
        if not self.lifter.counted:
            return self.writeback() + [
                f"__attribute__((musttail)) return uml_unit_dispatch({passing(aux=t)});"]
        fn, nb = self.temp(), self.temp()
        return self.writeback() + self.counted(self.count) + [
            f"if ({self.due()})",
            f"\t__attribute__((musttail)) return uml_unit_leave_continue({passing(aux=t)});",
            f"uint64_t {nb}; uml_unit_block {fn} = uml_unit_target_block(c, {t}, &{nb});",
            f"if ({fn} != 0)",
            f"\t__attribute__((musttail)) return {fn}({passing(nb)});",
            f"__attribute__((musttail)) return uml_unit_leave_continue({passing(aux=t)});"]

    # -- memory

    def access(self, kind, address_expr, size, ctype, pc_off, value=None):
        """A load into a fresh temporary (returned), or a store of `value`."""
        v = self.temp()
        if kind == "load":
            self.lines.append(f"{ctype} {v};")
            self.move(kind, address_expr, v, ctype, size, pc_off)
            return v
        self.lines.append(f"{ctype} {v} = ({ctype})({value});")
        self.move(kind, address_expr, v, ctype, size, pc_off)
        return None

    def move(self, kind, address_expr, v, ctype, size, pc_off):
        """Moves `size` bytes between the variable `v` and guest memory at
        `address_expr`: through the stack window, or the TLB, whose miss goes
        to an asm stub for a STUB_SIZES size, which keeps every register so
        the block makes no call, and to the runtime for others."""
        load = kind == "load"
        host = self.stack_host(address_expr, size, not load)
        if host is not None:
            self.lines.append(f"memcpy(&{v}, (const void *)(uintptr_t){host}, {size});" if load else
                              f"memcpy((void *)(uintptr_t){host}, &{v}, {size});")
            return
        a, e = self.temp(), self.temp()
        # A tagged address keeps its tag, as in the gadgets' probe: the TLB
        # keys an entry by the tagged page the guest uses.
        self.lines.append(f"uint64_t {a} = {address_expr};")
        fault = self.fault(pc_off)
        side = "read" if load else "write"
        self.lines += [
            f"const uml_unit_tlb_entry *{e} = &tlb[({a} >> UML_UNIT_PAGE_SHIFT) & UML_UNIT_TLB_MASK];",
            f"if (UML_LIKELY({e}->{side}_page == (({a} + {size - 1}) >> UML_UNIT_PAGE_SHIFT)))",
            f"\tmemcpy(&{v}, (const void *)(uintptr_t)({a} + {e}->read_delta), {size});" if load else
            f"\tmemcpy((void *)(uintptr_t)({a} + {e}->write_delta), &{v}, {size});"]
        if size in STUB_SIZES:
            label = f"S{self.start:x}_{self.temp()}"
            self.slow.append((label, fault))
            self.lines += ["else {", *["\t" + l for l in self.stub(kind, a, size, ctype, v, label)], "}"]
        else:
            call = f"uml_unit_{kind}(c, {a}, {size}, &{v})"
            self.lines += [f"else if (!{call}) {{", *fault, "}"]

    def stub(self, kind, a, size, ctype, v, label):
        """The slow path of an access of a STUB_SIZES size through its asm
        stub (unit_stubs.S), which goes to `label` for a fault: the address
        in x16, a value of at most 8 bytes in x16 (load) or x15 (store), one
        of 16 in x14 and x15."""
        r = self.temp()
        call = f"\"adr x17, 1f\\n\\tb _uml_unit_slow_{kind}{size}\\n\\tb %l[{label}]\\n1:\""
        clobbers = f": \"x17\", \"memory\", \"cc\" : {label});"
        lines = [f"register uint64_t {r} asm(\"x16\") = {a};"]
        integer = SLOW_TYPES.fullmatch(ctype)
        if size == 16:
            lo, hi, raw = self.temp(), self.temp(), self.temp()
            if kind == "load":
                return lines + [
                    f"register uint64_t {lo} asm(\"x14\"), {hi} asm(\"x15\");",
                    f"asm goto({call} : \"+r\"({r}), \"=r\"({lo}), \"=r\"({hi}) : {clobbers}",
                    f"uint64_t {raw}[2] = {{{lo}, {hi}}}; memcpy(&{v}, {raw}, 16);"]
            return lines + [
                f"uint64_t {raw}[2]; memcpy({raw}, &{v}, 16);",
                f"register uint64_t {lo} asm(\"x14\") = {raw}[0], {hi} asm(\"x15\") = {raw}[1];",
                f"asm goto({call} : \"+r\"({r}) : \"r\"({lo}), \"r\"({hi}) {clobbers}"]
        if kind == "load":
            convert = (f"{v} = ({ctype}){r};" if integer else
                       f"{{ uint64_t raw_ = {r}; memcpy(&{v}, &raw_, {size}); }}")
            return lines + [f"asm goto({call} : \"+r\"({r}) : {clobbers}", convert]
        w = self.temp()
        value = (f"(uint64_t)({v})" if integer else
                 f"({{ uint64_t raw_ = 0; memcpy(&raw_, &{v}, {size}); raw_; }})")
        return lines + [f"register uint64_t {w} asm(\"x15\") = {value};",
                        f"asm goto({call} : \"+r\"({r}) : \"r\"({w}) {clobbers}"]

    def render(self):
        head = [f"{self.lifter.linkage} {self.lifter.name(self.start)}({PARAMS})",
                "{",
                "uml_unit_cpu *__restrict s = c->cpu;",
                "(void)base;"] + self.stack_check()
        if self.uses_fp_environment:
            head += ["if (UML_UNLIKELY(!s->fp_active))", "\tuml_unit_activate_fp(c);"]
        if self.uses_fp:
            head += ["if (UML_UNLIKELY(!s->fp_loaded))", "\tuml_unit_access_fp(c);", "s->fp_dirty = 1;"]
        # The fault exit writes back every register the block writes, so
        # each holds its entry value until the block assigns it.
        loaded = self.loaded | (self.dirty if self.has_fault else set())
        for r in sorted(self.touched):
            head.append(f"uint64_t X{r}" + (f" = s->x[{r}];" if r in loaded else ";"))
        if self.flags_loaded or self.flags_dirty:
            if self.flags_loaded or self.has_fault:
                head.append("uint32_t N = s->nzcv >> 31 & 1, Z = s->nzcv >> 30 & 1, "
                            "C = s->nzcv >> 29 & 1, V = s->nzcv >> 28 & 1;")
            else:
                head.append("uint32_t N, Z, C, V;")
        if not self.has_fault:
            return "\n".join(head + ["\t" + l for l in self.lines] + ["}"])
        tail = []
        for label, fault in self.slow:
            tail += [f"{label}:"] + ["\t" + l for l in fault]
        tail += ["fault:"] + ["\t" + l for l in self.writeback(self.fault_flags()) + self.counted("fault_count")] + [
            f"\t__attribute__((musttail)) return uml_unit_leave_fault_at({passing(aux='fault_pc')});", "}"]
        count = " uint64_t fault_count;" if self.lifter.counted else ""
        return "\n".join(head + [f"uint64_t fault_pc;{count}", "{"] +
                         ["\t" + l for l in self.lines] + ["}"] + tail)


# ---------------------------------------------------------------- lowering


def shift_expr(value, kind, amount, sf):
    width = 64 if sf else 32
    t = "uint64_t" if sf else "uint32_t"
    st = "int64_t" if sf else "int32_t"
    if amount == 0:
        return value
    if kind == 0:
        return f"(({t})({value}) << {amount})"
    if kind == 1:
        return f"(({t})({value}) >> {amount})"
    if kind == 2:
        return f"(({t})(({st})({value}) >> {amount}))"
    return f"(({t})((({t})({value}) >> {amount}) | (({t})({value}) << {width - amount})))"


def extend_expr(value64, option, shift):
    ext = {
        0: "(uint64_t)(uint8_t)", 1: "(uint64_t)(uint16_t)", 2: "(uint64_t)(uint32_t)", 3: "(uint64_t)",
        4: "(uint64_t)(int64_t)(int8_t)", 5: "(uint64_t)(int64_t)(int16_t)",
        6: "(uint64_t)(int64_t)(int32_t)", 7: "(uint64_t)",
    }[option]
    e = f"({ext}({value64}))"
    return f"({e} << {shift})" if shift else e


def add_flags(b, a, x, r, sf, sub):
    """N, Z, C, V of r = a + x (+carry) or a - x, operands as C expressions
    already of the operation width."""
    t = "uint64_t" if sf else "uint32_t"
    top = 63 if sf else 31
    if sub:
        return (f"(uint32_t)({r} >> {top})", f"({r} == 0)", f"(({t}){a} >= ({t}){x})",
                f"(uint32_t)(((({a}) ^ ({x})) & (({a}) ^ {r})) >> {top})")
    return (f"(uint32_t)({r} >> {top})", f"({r} == 0)", f"({r} < ({t}){a})",
            f"(uint32_t)((~(({a}) ^ ({x})) & (({a}) ^ {r})) >> {top})")


def lower(b, w, off):
    """Emit instruction `w` at module offset `off` into block b. Returns the
    control kind: None (falls through), or a tuple describing the branch."""
    # ---- data processing, immediate
    op0 = bits(w, 28, 26)
    if bits(w, 28, 24) == 0b10000:  # ADR / ADRP
        rd = bits(w, 4, 0)
        imm = sext(bits(w, 23, 5) << 2 | bits(w, 30, 29), 21)
        if w >> 31:
            value = (off & ~0xfff) + (imm << 12)
        else:
            value = off + imm
        b.wx(rd, True, f"(base + {value & MASK64:#x}ULL)")
        return None
    if bits(w, 28, 23) == 0b100010:  # add/sub immediate
        sf, op, S, sh = w >> 31, bits(w, 30, 30), bits(w, 29, 29), bits(w, 22, 22)
        imm = bits(w, 21, 10) << (12 if sh else 0)
        rn, rd = bits(w, 9, 5), bits(w, 4, 0)
        t = "uint64_t" if sf else "uint32_t"
        a = b.temp()
        r = b.temp()
        b.lines.append(f"{t} {a} = {b.rx(rn, sf, sp=True)};")
        b.lines.append(f"{t} {r} = {a} {'-' if op else '+'} ({t}){imm:#x};")
        if S:
            b.set_flags(*add_flags(b, a, f"({t}){imm:#x}", r, sf, op))
            b.wx(rd, sf, r)
        else:
            b.wx(rd, sf, r, sp=True)
        return None
    if bits(w, 28, 23) == 0b100100:  # logical immediate
        sf, opc, n = w >> 31, bits(w, 30, 29), bits(w, 22, 22)
        if not sf and n:
            raise Unsupported
        mask = decode_bit_masks(n, bits(w, 15, 10), bits(w, 21, 16), 64 if sf else 32)
        if mask is None:
            raise Unsupported
        rn, rd = bits(w, 9, 5), bits(w, 4, 0)
        t = "uint64_t" if sf else "uint32_t"
        r = b.temp()
        opch = {0: "&", 1: "|", 2: "^", 3: "&"}[opc]
        b.lines.append(f"{t} {r} = {b.rx(rn, sf)} {opch} ({t}){mask:#x}ULL;")
        if opc == 3:
            b.set_flags(f"(uint32_t)({r} >> {63 if sf else 31})", f"({r} == 0)", "0", "0")
            b.wx(rd, sf, r)
        else:
            b.wx(rd, sf, r, sp=True)
        return None
    if bits(w, 28, 23) == 0b100101:  # move wide
        sf, opc, hw = w >> 31, bits(w, 30, 29), bits(w, 22, 21)
        if opc == 1 or (not sf and hw > 1):
            raise Unsupported
        imm = bits(w, 20, 5) << (16 * hw)
        rd = bits(w, 4, 0)
        width = 64 if sf else 32
        if opc == 0:
            b.wx(rd, sf, f"{(~imm) & ones(width):#x}ULL")
        elif opc == 2:
            b.wx(rd, sf, f"{imm:#x}ULL")
        else:
            keep = ones(width) & ~(0xffff << (16 * hw))
            b.wx(rd, sf, f"(({b.rx(rd, sf)} & {keep:#x}ULL) | {imm:#x}ULL)")
        return None
    if bits(w, 28, 23) == 0b100110:  # bitfield
        sf, opc, n = w >> 31, bits(w, 30, 29), bits(w, 22, 22)
        if opc == 3 or n != sf:
            raise Unsupported
        immr, imms = bits(w, 21, 16), bits(w, 15, 10)
        rn, rd = bits(w, 9, 5), bits(w, 4, 0)
        width = 64 if sf else 32
        t = "uint64_t" if sf else "uint32_t"
        st = "int64_t" if sf else "int32_t"
        src = b.rx(rn, sf)
        if imms >= immr:
            length, lsb_dst, field = imms - immr + 1, 0, f"(({t}){src} >> {immr})"
        else:
            length, lsb_dst, field = imms + 1, width - immr, f"({t}){src}"
        m = ones(length)
        if opc == 2:  # UBFM
            val = f"((({field}) & ({t}){m:#x}ULL) << {lsb_dst})"
        elif opc == 0:  # SBFM: sign-extend the field, then place it
            sh = width - length
            val = f"(({t})((({st})(({t})(({field}) << {sh})) >> {sh})) << {lsb_dst})"
            if lsb_dst:
                pass
        else:  # BFM
            dmask = (m << lsb_dst) & ones(width)
            val = (f"((({t}){b.rx(rd, sf)} & ({t}){(~dmask) & ones(width):#x}ULL) | "
                   f"(((({field}) & ({t}){m:#x}ULL) << {lsb_dst})))")
        b.wx(rd, sf, f"({t})({val})")
        return None
    if bits(w, 28, 23) == 0b100111:  # EXTR
        sf, n, o0 = w >> 31, bits(w, 22, 22), bits(w, 21, 21)
        if bits(w, 30, 29) or o0 or n != sf:
            raise Unsupported
        lsb = bits(w, 15, 10)
        rm, rn, rd = bits(w, 20, 16), bits(w, 9, 5), bits(w, 4, 0)
        width = 64 if sf else 32
        t = "uint64_t" if sf else "uint32_t"
        if lsb == 0:
            b.wx(rd, sf, b.rx(rm, sf))
        else:
            b.wx(rd, sf, f"(({t})(({t}){b.rx(rm, sf)} >> {lsb}) | ({t})(({t}){b.rx(rn, sf)} << {width - lsb}))")
        return None

    # ---- branches, exceptions, system
    if bits(w, 30, 26) == 0b00101:  # B, BL
        target = (off + sext(bits(w, 25, 0), 26) * 4) & MASK64
        return ("bl" if w >> 31 else "b", target)
    if bits(w, 30, 25) == 0b011010:  # CBZ/CBNZ
        sf, op = w >> 31, bits(w, 24, 24)
        target = off + sext(bits(w, 23, 5), 19) * 4
        cond = f"({b.rx(bits(w, 4, 0), sf)} {'!=' if op else '=='} 0)"
        return ("cond", target, cond)
    if bits(w, 30, 25) == 0b011011:  # TBZ/TBNZ
        bit = (w >> 31) << 5 | bits(w, 23, 19)
        op = bits(w, 24, 24)
        target = off + sext(bits(w, 18, 5), 14) * 4
        cond = f"((({b.rx(bits(w, 4, 0), True)} >> {bit}) & 1) {'!=' if op else '=='} 0)"
        return ("cond", target, cond)
    if bits(w, 31, 24) == 0b01010100 and not bits(w, 4, 4):  # B.cond
        target = off + sext(bits(w, 23, 5), 19) * 4
        cond = bits(w, 3, 0)
        b.flags_read()
        if cond >= 14:
            return ("b", target)
        return ("cond", target, CONDS[cond])
    if bits(w, 31, 25) == 0b1101011 and bits(w, 20, 10) == 0b11111000000 and not bits(w, 4, 0):
        opc = bits(w, 24, 21)
        rn = bits(w, 9, 5)
        if opc == 0:
            return ("br", b.rx(rn, True))
        if opc == 1:
            return ("blr", b.rx(rn, True))
        if opc == 2:
            return ("ret", b.rx(rn, True))
        raise Unsupported
    if (w & 0xffe0001f) == 0xd4000001:  # SVC
        return ("svc",)
    if (w & 0xfffff01f) == 0xd503201f:  # hints
        # The virtual CPU implements none of the hints' features (pointer
        # authentication, BTI, ...): every hint but YIELD, WFE and WFI, which
        # the streams run, is a NOP, as the gadgets select it.
        if bits(w, 11, 5) in (1, 2, 3):
            raise Unsupported
        return None
    if (w & 0xfffff0ff) == 0xd50330bf:  # DMB
        b.lines.append("__atomic_thread_fence(__ATOMIC_SEQ_CST);")
        return None
    if (w & 0xffffffe0) == 0xd53bd040:  # MRS Xt, TPIDR_EL0
        b.wx(bits(w, 4, 0), True, "s->tls")
        return None
    if (w & 0xffffffe0) == 0xd53b4200:  # MRS Xt, NZCV
        b.flags_read()
        b.wx(bits(w, 4, 0), True,
             "((uint64_t)N << 31 | (uint64_t)Z << 30 | (uint64_t)C << 29 | (uint64_t)V << 28)")
        return None
    if (w & 0xffffffe0) == 0xd51b4200:  # MSR NZCV, Xt
        v = b.temp()
        b.lines.append(f"uint64_t {v} = {b.rx(bits(w, 4, 0), True)};")
        b.set_flags(f"(uint32_t)({v} >> 31 & 1)", f"(uint32_t)({v} >> 30 & 1)",
                    f"(uint32_t)({v} >> 29 & 1)", f"(uint32_t)({v} >> 28 & 1)")
        return None

    # ---- Advanced SIMD and floating point: the host runs the same instruction
    if bits(w, 27, 25) == 0b111:
        return lower_passthrough(b, w, off)

    # ---- loads and stores
    if (w & 0x3b200c00) == 0x19000400:  # CPY, CPYF, SET (FEAT_MOPS)
        return lower_mops(b, w, off)
    if (w & 0xbfbf0000) == 0x0c000000 or (w & 0xbfa00000) == 0x0c800000:  # LD1/ST1, multiple
        return lower_vector_structures(b, w, off)
    if (w & 0xbffff000) == 0x0d40c000 or (w & 0xbfe0f000) == 0x0dc0c000:  # LD1R
        return lower_vector_replicate(b, w, off)
    if bits(w, 26, 26) and not bits(w, 25, 25) and bits(w, 29, 27) in (0b111, 0b101, 0b011):
        return lower_vector_load_store(b, w, off)
    if (w & 0x3f000000) == 0x08000000 and bits(w, 23, 23) and bits(w, 21, 21) == 0 and bits(w, 20, 16) == 31 \
            and bits(w, 14, 10) == 31 and bits(w, 15, 15):  # LDAR / STLR
        return lower_ordered(b, w, off)
    if (w & 0x3fa07c00) == 0x08007c00:  # LDXR / LDAXR / STXR / STLXR
        return lower_exclusive(b, w, off)
    if (w & 0xfffff0ff) == 0xd503305f:  # CLREX
        b.lines += ["s->exclusive_key = 0;", '__asm__ volatile("clrex" ::: "memory");']
        return None
    if (w & 0x3f200c00) == 0x38200000 and (not bits(w, 15, 15) or bits(w, 14, 12) == 0):
        return lower_atomic(b, w, off)  # LD<op>, ST<op>, SWP
    if (w & 0x3fa07c00) == 0x08a07c00:  # CAS
        return lower_atomic(b, w, off)
    if bits(w, 29, 27) == 0b111 and not bits(w, 26, 26) and not bits(w, 25, 25):
        return lower_load_store(b, w, off)
    if bits(w, 29, 27) == 0b101 and not bits(w, 26, 26) and not bits(w, 25, 25):
        return lower_pair(b, w, off)
    if bits(w, 29, 27) == 0b011 and bits(w, 25, 24) == 0 and not bits(w, 26, 26):
        opc = w >> 30
        if opc == 3:
            return None  # PRFM literal
        address = off + sext(bits(w, 23, 5), 19) * 4
        rt = bits(w, 4, 0)
        if opc == 0:
            v = b.access("load", f"base + {address:#x}ULL", 4, "uint32_t", off)
            b.wx(rt, True, f"(uint64_t){v}")
        elif opc == 1:
            v = b.access("load", f"base + {address:#x}ULL", 8, "uint64_t", off)
            b.wx(rt, True, v)
        else:
            v = b.access("load", f"base + {address:#x}ULL", 4, "int32_t", off)
            b.wx(rt, True, f"(uint64_t)(int64_t){v}")
        return None

    # ---- data processing, register
    if bits(w, 28, 24) == 0b01010:  # logical shifted register
        sf, opc, sh, nbit = w >> 31, bits(w, 30, 29), bits(w, 23, 22), bits(w, 21, 21)
        amount = bits(w, 15, 10)
        if not sf and amount >= 32:
            raise Unsupported
        rm, rn, rd = bits(w, 20, 16), bits(w, 9, 5), bits(w, 4, 0)
        t = "uint64_t" if sf else "uint32_t"
        m = shift_expr(b.rx(rm, sf), sh, amount, sf)
        if nbit:
            m = f"({t})~{m}"
        r = b.temp()
        opch = {0: "&", 1: "|", 2: "^", 3: "&"}[opc]
        b.lines.append(f"{t} {r} = ({t}){b.rx(rn, sf)} {opch} ({t}){m};")
        if opc == 3:
            b.set_flags(f"(uint32_t)({r} >> {63 if sf else 31})", f"({r} == 0)", "0", "0")
        b.wx(rd, sf, r)
        return None
    if bits(w, 28, 24) == 0b01011:  # add/sub shifted or extended register
        sf, op, S = w >> 31, bits(w, 30, 30), bits(w, 29, 29)
        rm, rn, rd = bits(w, 20, 16), bits(w, 9, 5), bits(w, 4, 0)
        t = "uint64_t" if sf else "uint32_t"
        if bits(w, 21, 21):  # extended
            if bits(w, 23, 22):
                raise Unsupported
            option, shift = bits(w, 15, 13), bits(w, 12, 10)
            if shift > 4:
                raise Unsupported
            m = f"({t}){extend_expr(b.rx(rm, True), option, shift)}"
            a_src = b.rx(rn, sf, sp=True)
            dst_sp = not S
        else:
            sh, amount = bits(w, 23, 22), bits(w, 15, 10)
            if sh == 3 or (not sf and amount >= 32):
                raise Unsupported
            m = shift_expr(b.rx(rm, sf), sh, amount, sf)
            a_src = b.rx(rn, sf)
            dst_sp = False
        a, x, r = b.temp(), b.temp(), b.temp()
        b.lines.append(f"{t} {a} = {a_src}; {t} {x} = ({t}){m}; {t} {r} = {a} {'-' if op else '+'} {x};")
        if S:
            b.set_flags(*add_flags(b, a, x, r, sf, op))
        b.wx(rd, sf, r, sp=dst_sp)
        return None
    if bits(w, 28, 21) == 0b11010000 and not bits(w, 15, 10):  # ADC/SBC
        sf, op, S = w >> 31, bits(w, 30, 30), bits(w, 29, 29)
        rm, rn, rd = bits(w, 20, 16), bits(w, 9, 5), bits(w, 4, 0)
        t = "uint64_t" if sf else "uint32_t"
        wide = "unsigned __int128" if sf else "uint64_t"
        top = 63 if sf else 31
        b.flags_read()
        a, x, r, sm = b.temp(), b.temp(), b.temp(), b.temp()
        xm = f"({t})~({t}){b.rx(rm, sf)}" if op else f"({t}){b.rx(rm, sf)}"
        b.lines.append(f"{t} {a} = {b.rx(rn, sf)}; {t} {x} = {xm}; "
                       f"{wide} {sm} = ({wide}){a} + {x} + C; {t} {r} = ({t}){sm};")
        if S:
            b.set_flags(f"(uint32_t)({r} >> {top})", f"({r} == 0)", f"(uint32_t)({sm} >> {top + 1})",
                        f"(uint32_t)((~({a} ^ {x}) & ({a} ^ {r})) >> {top})")
        b.wx(rd, sf, r)
        return None
    if bits(w, 29, 21) == 0b111010010 and not bits(w, 10, 10) and not bits(w, 4, 4):  # CCMN/CCMP
        sf, op = w >> 31, bits(w, 30, 30)
        cond, nzcv = bits(w, 15, 12), bits(w, 3, 0)
        rn = bits(w, 9, 5)
        t = "uint64_t" if sf else "uint32_t"
        x_expr = f"({t}){bits(w, 20, 16):#x}" if bits(w, 11, 11) else f"({t}){b.rx(bits(w, 20, 16), sf)}"
        b.flags_read()
        a, x, r, k = b.temp(), b.temp(), b.temp(), b.temp()
        b.lines.append(f"int {k} = {CONDS[cond]};")
        b.lines.append(f"{t} {a} = {b.rx(rn, sf)}; {t} {x} = {x_expr}; {t} {r} = {a} {'-' if op else '+'} {x};")
        fn, fz, fc, fv = add_flags(b, a, x, r, sf, op)
        b.set_flags(f"({k} ? {fn} : {nzcv >> 3 & 1})", f"({k} ? {fz} : {nzcv >> 2 & 1})",
                    f"({k} ? {fc} : {nzcv >> 1 & 1})", f"({k} ? {fv} : {nzcv & 1})")
        return None
    if bits(w, 29, 21) == 0b011010100 and bits(w, 11, 11) == 0:  # conditional select
        sf, op, op2 = w >> 31, bits(w, 30, 30), bits(w, 10, 10)
        rm, cond, rn, rd = bits(w, 20, 16), bits(w, 15, 12), bits(w, 9, 5), bits(w, 4, 0)
        t = "uint64_t" if sf else "uint32_t"
        b.flags_read()
        other = {(0, 0): f"({t}){b.rx(rm, sf)}", (0, 1): f"({t})({b.rx(rm, sf)} + 1)",
                 (1, 0): f"({t})~{b.rx(rm, sf)}", (1, 1): f"({t})(0 - ({t}){b.rx(rm, sf)})"}[(op, op2)]
        b.wx(rd, sf, f"({CONDS[cond]} ? ({t}){b.rx(rn, sf)} : {other})")
        return None
    if bits(w, 30, 21) == 0b0011010110:  # data processing, 2 source
        sf, opcode = w >> 31, bits(w, 15, 10)
        rm, rn, rd = bits(w, 20, 16), bits(w, 9, 5), bits(w, 4, 0)
        t = "uint64_t" if sf else "uint32_t"
        st = "int64_t" if sf else "int32_t"
        width = 64 if sf else 32
        a, m = b.temp(), b.temp()
        b.lines.append(f"{t} {a} = {b.rx(rn, sf)}; {t} {m} = {b.rx(rm, sf)};")
        if opcode == 2:
            b.wx(rd, sf, f"({m} ? {a} / {m} : 0)")
        elif opcode == 3:
            mn = 1 << (width - 1)
            b.wx(rd, sf, f"({m} == 0 ? 0 : ({a} == ({t}){mn:#x}ULL && ({st}){m} == -1) ? {a} : ({t})(({st}){a} / ({st}){m}))")
        elif opcode in (8, 9, 10, 11):
            amt = f"({m} & {width - 1})"
            if opcode == 8:
                b.wx(rd, sf, f"({t})({a} << {amt})")
            elif opcode == 9:
                b.wx(rd, sf, f"({t})({a} >> {amt})")
            elif opcode == 10:
                b.wx(rd, sf, f"({t})(({st}){a} >> {amt})")
            else:
                b.wx(rd, sf, f"({t})(({a} >> {amt}) | ({a} << (({width} - {amt}) & {width - 1})))")
        elif 16 <= opcode <= 23:  # CRC32{B,H,W,X}, CRC32C{B,H,W,X}: the host's own
            size = opcode & 3
            if (size == 3) != bool(sf):
                raise Unsupported
            mnemonic = ("crc32c" if opcode & 4 else "crc32") + "bhwx"[size]
            r = b.temp()
            b.lines.append(f'uint32_t {r}; __asm__(".arch_extension crc\\n\\t{mnemonic} %w0, %w1, %{"x" if size == 3 else "w"}2"'
                           f' : "=r"({r}) : "r"((uint32_t){a}), "r"({m}));')
            b.wx(rd, False, r)
        else:
            raise Unsupported
        return None
    if bits(w, 30, 21) == 0b1011010110 and bits(w, 20, 16) == 0:  # data processing, 1 source
        sf, opcode = w >> 31, bits(w, 15, 10)
        rn, rd = bits(w, 9, 5), bits(w, 4, 0)
        t = "uint64_t" if sf else "uint32_t"
        width = 64 if sf else 32
        a = b.temp()
        b.lines.append(f"{t} {a} = {b.rx(rn, sf)};")
        if opcode == 0:
            b.wx(rd, sf, f"__builtin_bitreverse{width}({a})")
        elif opcode == 1:
            mask = 0x00ff00ff00ff00ff & ones(width)
            b.wx(rd, sf, f"({t})((({a} >> 8) & ({t}){mask:#x}ULL) | (({a} & ({t}){mask:#x}ULL) << 8))")
        elif opcode == 2 and not sf:
            b.wx(rd, sf, f"__builtin_bswap32({a})")
        elif opcode == 2:
            b.wx(rd, sf, f"__builtin_rotateleft64(__builtin_bswap64({a}), 32)")
        elif opcode == 3 and sf:
            b.wx(rd, sf, f"__builtin_bswap64({a})")
        elif opcode == 4:
            fn = "__builtin_clzll" if sf else "__builtin_clz"
            b.wx(rd, sf, f"({a} ? ({t}){fn}({a}) : {width})")
        elif opcode == 5:
            st = "int64_t" if sf else "int32_t"
            fn = "__builtin_clzll" if sf else "__builtin_clz"
            x = b.temp()
            b.lines.append(f"{t} {x} = {a} ^ ({t})(({st}){a} >> {width - 1});")
            b.wx(rd, sf, f"({x} ? ({t}){fn}({x}) - 1 : {width - 1})")
        else:
            raise Unsupported
        return None
    if bits(w, 28, 24) == 0b11011 and not bits(w, 30, 29):  # data processing, 3 source
        sf, op31, o0 = w >> 31, bits(w, 23, 21), bits(w, 15, 15)
        rm, ra, rn, rd = bits(w, 20, 16), bits(w, 14, 10), bits(w, 9, 5), bits(w, 4, 0)
        t = "uint64_t" if sf else "uint32_t"
        if op31 == 0:
            b.wx(rd, sf, f"({t})({b.rx(ra, sf)} {'-' if o0 else '+'} ({t})({t}){b.rx(rn, sf)} * ({t}){b.rx(rm, sf)})")
        elif sf and op31 in (1, 5):
            cast = "(int64_t)(int32_t)" if op31 == 1 else "(uint64_t)(uint32_t)"
            b.wx(rd, True, f"({b.rx(ra, True)} {'-' if o0 else '+'} (uint64_t)({cast}{b.rx(rn, False)} * {cast}{b.rx(rm, False)}))")
        elif sf and op31 in (2, 6) and not o0:
            if op31 == 2:
                b.wx(rd, True, f"(uint64_t)(((__int128)(int64_t){b.rx(rn, True)} * (int64_t){b.rx(rm, True)}) >> 64)")
            else:
                b.wx(rd, True, f"(uint64_t)(((unsigned __int128){b.rx(rn, True)} * {b.rx(rm, True)}) >> 64)")
        else:
            raise Unsupported
        return None
    raise Unsupported


LOAD_TYPES = {  # (size, opc) -> (bytes, ctype, result expression template, is_store, width64)
    (0, 0): (1, "uint8_t", None), (0, 1): (1, "uint8_t", "(uint64_t){v}"),
    (0, 2): (1, "int8_t", "(uint64_t)(int64_t){v}"), (0, 3): (1, "int8_t", "(uint64_t)(uint32_t)(int32_t){v}"),
    (1, 0): (2, "uint16_t", None), (1, 1): (2, "uint16_t", "(uint64_t){v}"),
    (1, 2): (2, "int16_t", "(uint64_t)(int64_t){v}"), (1, 3): (2, "int16_t", "(uint64_t)(uint32_t)(int32_t){v}"),
    (2, 0): (4, "uint32_t", None), (2, 1): (4, "uint32_t", "(uint64_t){v}"),
    (2, 2): (4, "int32_t", "(uint64_t)(int64_t){v}"),
    (3, 0): (8, "uint64_t", None), (3, 1): (8, "uint64_t", "{v}"),
}


def lower_load_store(b, w, off):
    size, opc = w >> 30, bits(w, 23, 22)
    rn, rt = bits(w, 9, 5), bits(w, 4, 0)
    if size == 3 and opc == 2:
        return None  # PRFM
    kind = LOAD_TYPES.get((size, opc))
    if kind is None:
        raise Unsupported
    nbytes, ctype, result = kind
    writeback = None
    if bits(w, 25, 24) == 0b01:  # unsigned offset
        address = f"({b.rx(rn, True, sp=True)} + {bits(w, 21, 10) << size:#x}ULL)"
    elif bits(w, 25, 24) == 0 and not bits(w, 21, 21):
        imm = sext(bits(w, 20, 12), 9)
        mode = bits(w, 11, 10)
        base_reg = b.rx(rn, True, sp=True)
        if mode == 0:
            address = f"({base_reg} + {imm & MASK64:#x}ULL)"
        elif mode == 1:  # post
            address = base_reg
            writeback = f"({base_reg} + {imm & MASK64:#x}ULL)"
        elif mode == 3:  # pre
            address = f"({base_reg} + {imm & MASK64:#x}ULL)"
            writeback = address
        else:
            raise Unsupported  # unprivileged
        if writeback is not None and rn == rt and rn != 31:
            raise Unsupported
    elif bits(w, 25, 24) == 0 and bits(w, 21, 21) and bits(w, 11, 10) == 0b10:
        option, S = bits(w, 15, 13), bits(w, 12, 12)
        if option not in (2, 3, 6, 7):
            raise Unsupported
        m = extend_expr(b.rx(bits(w, 20, 16), True), option, size if S else 0)
        address = f"({b.rx(rn, True, sp=True)} + {m})"
    else:
        raise Unsupported
    a = b.temp()
    b.lines.append(f"uint64_t {a} = {address};")
    if result is None:
        b.access("store", a, nbytes, ctype, off, value=b.rx(rt, True))
    else:
        v = b.access("load", a, nbytes, ctype, off)
        b.wx(rt, True, result.format(v=v))
    if writeback is not None:
        imm = sext(bits(w, 20, 12), 9)
        # pre-index: the address is the new base; post-index: base + imm
        b.wx(rn, True, a if bits(w, 11, 10) == 3 else f"({a} + {imm & MASK64:#x}ULL)", sp=True)
    return None


VECTOR_CTYPES = {1: "uint8_t", 2: "uint16_t", 4: "uint32_t", 8: "uint64_t", 16: "unsigned __int128"}


def vector_load(b, rt, value, n):
    b.lines.append(f"memcpy(s->v[{rt}], &{value}, {n});")
    if n < 16:
        b.lines.append(f"memset(s->v[{rt}] + {n}, 0, {16 - n});")


def vector_value(b, rt, n):
    v = b.temp()
    b.lines.append(f"{VECTOR_CTYPES[n]} {v}; memcpy(&{v}, s->v[{rt}], {n});")
    return v


def lower_vector_load_store(b, w, off):
    """LDR/STR/LDP/STP/LDUR/STUR/LDNP/STNP and literal loads of B, H, S, D
    and Q registers."""
    b.uses_fp = True
    rt = bits(w, 4, 0)
    if bits(w, 29, 27) == 0b011:  # literal
        if bits(w, 25, 24):
            raise Unsupported
        n = {0: 4, 1: 8, 2: 16}.get(w >> 30)
        if n is None:
            raise Unsupported
        address = off + sext(bits(w, 23, 5), 19) * 4
        v = b.access("load", f"base + {address:#x}ULL", n, VECTOR_CTYPES[n], off)
        vector_load(b, rt, v, n)
        return None
    if bits(w, 29, 27) == 0b101:  # pair
        opc, typ, L = w >> 30, bits(w, 24, 23), bits(w, 22, 22)
        n = {0: 4, 1: 8, 2: 16}.get(opc)
        if n is None:
            raise Unsupported
        rt2, rn = bits(w, 14, 10), bits(w, 9, 5)
        if L and rt == rt2:
            raise Unsupported
        imm = sext(bits(w, 21, 15), 7) * n
        base_reg = b.rx(rn, True, sp=True)
        a = b.temp()
        if typ == 1:
            b.lines.append(f"uint64_t {a} = {base_reg};")
        else:
            b.lines.append(f"uint64_t {a} = {base_reg} + {imm & MASK64:#x}ULL;")
        ctype = f"struct {{ {VECTOR_CTYPES[n]} lo, hi; }}"
        if L:
            v = b.access("load", a, 2 * n, ctype, off)
            for reg, half in ((rt, "lo"), (rt2, "hi")):
                b.lines.append(f"memcpy(s->v[{reg}], &{v}.{half}, {n});")
                if n < 16:
                    b.lines.append(f"memset(s->v[{reg}] + {n}, 0, {16 - n});")
        else:
            pair = b.temp()
            b.lines.append(f"{ctype} {pair}; memcpy(&{pair}.lo, s->v[{rt}], {n}); memcpy(&{pair}.hi, s->v[{rt2}], {n});")
            store_pair(b, a, pair, 2 * n, off)
        if typ == 1:
            b.wx(rn, True, f"({a} + {imm & MASK64:#x}ULL)", sp=True)
        elif typ == 3:
            b.wx(rn, True, a, sp=True)
        return None
    # single register
    size, opc = w >> 30, bits(w, 23, 22)
    if opc & 2:
        if size:
            raise Unsupported
        n, scale = 16, 4
    else:
        n, scale = 1 << size, size
    load = opc & 1
    rn = bits(w, 9, 5)
    base_reg = b.rx(rn, True, sp=True)
    writeback = None
    if bits(w, 25, 24) == 0b01:
        address = f"({base_reg} + {bits(w, 21, 10) << scale:#x}ULL)"
    elif not bits(w, 21, 21):
        imm = sext(bits(w, 20, 12), 9)
        mode = bits(w, 11, 10)
        if mode == 0:
            address = f"({base_reg} + {imm & MASK64:#x}ULL)"
        elif mode == 1:
            address, writeback = base_reg, imm
        elif mode == 3:
            address, writeback = f"({base_reg} + {imm & MASK64:#x}ULL)", "PRE"
        else:
            raise Unsupported
    elif bits(w, 11, 10) == 0b10:
        option, S = bits(w, 15, 13), bits(w, 12, 12)
        if option not in (2, 3, 6, 7):
            raise Unsupported
        address = f"({base_reg} + {extend_expr(b.rx(bits(w, 20, 16), True), option, scale if S else 0)})"
    else:
        raise Unsupported
    a = b.temp()
    b.lines.append(f"uint64_t {a} = {address};")
    if load:
        v = b.access("load", a, n, VECTOR_CTYPES[n], off)
        vector_load(b, rt, v, n)
    else:
        v = vector_value(b, rt, n)
        b.access("store", a, n, VECTOR_CTYPES[n], off, value=v)
    if writeback == "PRE":
        b.wx(rn, True, a, sp=True)
    elif writeback is not None:
        b.wx(rn, True, f"({a} + {writeback & MASK64:#x}ULL)", sp=True)
    return None


def lower_mops(b, w, off):
    """A CPY, CPYF or SET stage, which the runtime runs on CpuState as the
    gadgets do: the registers go there first, the pinned ones it reads too
    (a SET reads its value from the source field), and come back after."""
    destination, count, source = bits(w, 4, 0), bits(w, 9, 5), bits(w, 20, 16)
    copies = bits(w, 23, 22) != 3
    b.lines += b.writeback() + [f"s->x[{reg}] = X{reg};" for reg in (destination, count, source)
                                if reg in PINNED_X]
    r = b.temp()
    b.lines.append(f"int {r} = uml_unit_mops(c, {w:#x}U);")
    for reg in (destination, count) + ((source,) if copies else ()):
        if reg != 31:
            b.wx(reg, True, f"s->x[{reg}]")
    b.set_flags("(uint32_t)(s->nzcv >> 31 & 1)", "(uint32_t)(s->nzcv >> 30 & 1)",
                "(uint32_t)(s->nzcv >> 29 & 1)", "(uint32_t)(s->nzcv >> 28 & 1)")
    fault = b.fault(off)
    b.lines += [f"if (UML_UNLIKELY({r} == 0))", *fault,
                f"if (UML_UNLIKELY({r} != 1)) {{",
                *b.leave(f"base + {off:#x}ULL", "UML_UNIT_CONTINUE", b.count), "}"]
    return None


def lower_vector_structures(b, w, off):
    """LD1 and ST1 of one to four consecutive registers, with no offset or
    post-indexed: the bytes of the registers in order, as one access."""
    count = {0b0111: 1, 0b1010: 2, 0b0110: 3, 0b0010: 4}.get(bits(w, 15, 12))
    if count is None:
        raise Unsupported  # LD2-LD4 and ST2-ST4 interleave
    b.uses_fp = True
    n = 16 if bits(w, 30, 30) else 8
    rt, rn = bits(w, 4, 0), bits(w, 9, 5)
    total = n * count
    registers = [(rt + i) % 32 for i in range(count)]
    a = b.temp()
    b.lines.append(f"uint64_t {a} = {b.rx(rn, True, sp=True)};")
    ctype = f"struct {{ unsigned char bytes[{total}]; }}"
    if bits(w, 22, 22):
        v = b.access("load", a, total, ctype, off)
        for i, reg in enumerate(registers):
            b.lines.append(f"memcpy(s->v[{reg}], {v}.bytes + {i * n}, {n});")
            if n < 16:
                b.lines.append(f"memset(s->v[{reg}] + {n}, 0, {16 - n});")
    else:
        group = b.temp()
        b.lines.append(f"{ctype} {group};")
        for i, reg in enumerate(registers):
            b.lines.append(f"memcpy({group}.bytes + {i * n}, s->v[{reg}], {n});")
        store_pair(b, a, group, total, off)
    if bits(w, 23, 23):
        rm = bits(w, 20, 16)
        b.wx(rn, True, f"({a} + {f'{total:#x}ULL' if rm == 31 else b.rx(rm, True)})", sp=True)
    return None


def lower_vector_replicate(b, w, off):
    """LD1R: one element loaded into every lane, with no offset or
    post-indexed."""
    b.uses_fp = True
    e = 1 << bits(w, 11, 10)
    width = 16 if bits(w, 30, 30) else 8
    rt, rn = bits(w, 4, 0), bits(w, 9, 5)
    a = b.temp()
    b.lines.append(f"uint64_t {a} = {b.rx(rn, True, sp=True)};")
    v = b.access("load", a, e, VECTOR_CTYPES[e], off)
    r = b.temp()
    b.lines.append(f"unsigned char {r}[16] = {{0}};")
    b.lines.append(f"for (int i = 0; i < {width // e}; i++) memcpy({r} + i * {e}, &{v}, {e});")
    b.lines.append(f"memcpy(s->v[{rt}], {r}, 16);")
    if bits(w, 23, 23):
        rm = bits(w, 20, 16)
        b.wx(rn, True, f"({a} + {f'{e:#x}ULL' if rm == 31 else b.rx(rm, True)})", sp=True)
    return None


def store_pair(b, a, pair, size, off):
    b.move("store", a, pair, "struct", size, off)


def lower_ordered(b, w, off):
    """LDAR and STLR of general registers. An unaligned one leaves before it,
    so the streams raise what the architecture asks for."""
    size, L = w >> 30, bits(w, 22, 22)
    rn, rt = bits(w, 9, 5), bits(w, 4, 0)
    n = 1 << size
    ctype = {1: "uint8_t", 2: "uint16_t", 4: "uint32_t", 8: "uint64_t"}[n]
    a, h = b.temp(), b.temp()
    b.lines.append(f"uint64_t {a} = UML_UNIT_ADDR({b.rx(rn, True, sp=True)});")
    leave = b.leave(f"base + 0x{off:x}ULL", "UML_UNIT_CONTINUE", b.count)
    if n > 1:
        b.lines += [f"if (UML_UNLIKELY({a} & {n - 1})) {{", *leave, "}"]
    if L:
        b.lines += [f"const void *{h} = uml_unit_read_hit(c, {a}, {n});",
                    f"if (UML_UNLIKELY({h} == 0)) {{ {ctype} probe_; if (!uml_unit_load(c, {a}, {n}, &probe_)) {{",
                    *b.fault(off),
                    f"}} {h} = uml_unit_read_hit(c, {a}, {n}); if ({h} == 0) {{", *leave, "} }"]
        v = b.temp()
        b.lines.append(f"{ctype} {v} = __atomic_load_n((const {ctype} *){h}, __ATOMIC_ACQUIRE);")
        b.wx(rt, True, f"(uint64_t){v}")
    else:
        value = b.rx(rt, True)
        b.lines += [f"void *{h} = uml_unit_write_hit(c, {a}, {n});",
                    f"if (UML_UNLIKELY({h} == 0)) {{", *leave, "}",
                    f"__atomic_store_n(({ctype} *){h}, ({ctype}){value}, __ATOMIC_RELEASE);"]
    return None


OPERAND = re.compile(
    r"(\{[^}]*\})"                                              # register list
    r"|\bv(\d+)(\.\d*[bhsdq](?:\[\d+\])?|\.[bhsdq]\[\d+\])?\b"  # vector
    r"|\b([bhsdq])(\d+)\b"                                       # scalar FP
    r"|\b([xw])(\d+)\b")                                         # general
FLAGS_WRITTEN = {"fcmp", "fcmpe", "fccmp", "fccmpe"}
FLAGS_READ = {"fccmp", "fccmpe", "fcsel"}


def lower_passthrough(b, w, off):
    """An Advanced SIMD or floating-point data-processing instruction, run as
    the host's own: its disassembly with every register an asm operand. The
    first register operand is the destination (read and written) except for
    the comparisons, which write NZCV."""
    text = b.lifter.disassembly(off)
    if text is None:
        raise Unsupported
    mnemonic, operands = text
    if not re.fullmatch(r"[a-z0-9.]+", mnemonic) or re.search(r"\b[zp]\d+", operands):
        raise Unsupported
    b.uses_fp = b.uses_fp_environment = True
    vectors = {}   # guest register -> operand name
    generals = {}
    order = []     # (kind, register) in operand order
    lists = []

    def substitute(m):
        if m.group(1):
            members = re.findall(r"v(\d+)(\.\d*[bhsdq])", m.group(1))
            if not members:
                raise Unsupported
            names = []
            for reg, suffix in members:
                fixed = 24 + len(lists)
                lists.append((int(reg), fixed))
                names.append(f"v{fixed}{suffix}")
            return "{" + ", ".join(names) + "}"
        if m.group(2) is not None:
            reg = int(m.group(2))
            vectors.setdefault(reg, f"v{reg}")
            order.append(("v", reg))
            return f"%[v{reg}]{m.group(3) or ''}"
        if m.group(4) is not None:
            reg = int(m.group(5))
            vectors.setdefault(reg, f"v{reg}")
            order.append(("v", reg))
            return f"%{m.group(4)}[v{reg}]"
        reg = int(m.group(7))
        generals.setdefault(reg, f"x{reg}")
        order.append(("x", reg))
        return f"%{m.group(6)}[x{reg}]"

    template = OPERAND.sub(substitute, operands)
    if len(lists) > 4:
        raise Unsupported
    destination = order[0] if order and mnemonic not in FLAGS_WRITTEN else None
    outputs, inputs, after = [], [], []
    lines = ["{"]
    for reg, name in vectors.items():
        lines.append(f"uml_unit_v16 {name}; memcpy(&{name}, s->v[{reg}], 16);")
        if destination == ("v", reg):
            outputs.append(f'[{name}] "+w"({name})')
            after.append(f"memcpy(s->v[{reg}], &{name}, 16);")
        else:
            inputs.append(f'[{name}] "w"({name})')
    for reg, name in generals.items():
        lines.append(f"uint64_t {name} = {b.rx(reg, True)};")
        if destination == ("x", reg):
            outputs.append(f'[{name}] "+r"({name})')
        else:
            inputs.append(f'[{name}] "r"({name})')
    for index, (reg, fixed) in enumerate(lists):
        lines.append(f'register uml_unit_v16 l{index} __asm__("v{fixed}"); memcpy(&l{index}, s->v[{reg}], 16);')
        inputs.append(f'"w"(l{index})')
    asm = f"{mnemonic} {template}"
    clobbers = []
    if mnemonic in FLAGS_READ:
        b.flags_read()
        lines.append("uint64_t nzcv_in = (uint64_t)N << 31 | (uint64_t)Z << 30 | (uint64_t)C << 29 | (uint64_t)V << 28;")
        inputs.append('[nzcv_in] "r"(nzcv_in)')
        asm = "msr nzcv, %x[nzcv_in]\\n\\t" + asm
        clobbers.append('"cc"')
    if mnemonic in FLAGS_WRITTEN:
        lines.append("uint64_t nzcv_out;")
        outputs.append('[nzcv_out] "=r"(nzcv_out)')
        asm += "\\n\\tmrs %x[nzcv_out], nzcv"
        clobbers.append('"cc"')
    lines.append(f'__asm__ volatile("{asm}" : {", ".join(outputs)} : {", ".join(inputs)}'
                 + (f" : {', '.join(clobbers)}" if clobbers else "") + ");")
    lines += after
    b.lines += lines
    if destination is not None and destination[0] == "x":
        b.wx(destination[1], True, f"x{destination[1]}")
    if mnemonic in FLAGS_WRITTEN:
        b.set_flags("(uint32_t)(nzcv_out >> 31 & 1)", "(uint32_t)(nzcv_out >> 30 & 1)",
                    "(uint32_t)(nzcv_out >> 29 & 1)", "(uint32_t)(nzcv_out >> 28 & 1)")
    b.lines.append("}")
    return None


ATOMIC_OPERATIONS = ("ldadd", "ldclr", "ldeor", "ldset", "ldsmax", "ldsmin", "ldumax", "ldumin")


def lower_atomic(b, w, off):
    """An LSE atomic of one general register (LD<op>, ST<op>, SWP, CAS), run
    as the host's own instruction on the translated address, which must be
    writable as for any store. An unaligned one leaves before it, so the
    streams raise what the architecture asks for."""
    size = w >> 30
    n = 1 << size
    rs, rn, rt = bits(w, 20, 16), bits(w, 9, 5), bits(w, 4, 0)
    compare = bits(w, 29, 23) == 0b0010001
    if compare:
        acquire, release, operation = bits(w, 22, 22), bits(w, 15, 15), "cas"
    else:
        acquire, release = bits(w, 23, 23), bits(w, 22, 22)
        operation = "swp" if bits(w, 15, 15) else ATOMIC_OPERATIONS[bits(w, 14, 12)]
    mnemonic = operation + ("a" if acquire else "") + ("l" if release else "") + \
        {1: "b", 2: "h", 4: "", 8: ""}[n]
    reg = "x" if n == 8 else "w"
    a, e, h = b.temp(), b.temp(), b.temp()
    b.lines.append(f"uint64_t {a} = UML_UNIT_ADDR({b.rx(rn, True, sp=True)});")
    if n > 1:
        b.lines += [f"if (UML_UNLIKELY({a} & {n - 1})) {{",
                    *b.leave(f"base + 0x{off:x}ULL", "UML_UNIT_CONTINUE", b.count), "}"]
    fault = b.fault(off)
    b.lines += [
        f"const uml_unit_tlb_entry *{e} = &c->tlb[({a} >> UML_UNIT_PAGE_SHIFT) & UML_UNIT_TLB_MASK];",
        f"uint64_t {h};",
        f"if (UML_LIKELY({e}->write_page == ({a} >> UML_UNIT_PAGE_SHIFT))) {h} = {a} + {e}->write_delta;",
        f"else if (({h} = uml_unit_store_address(c, {a})) == 0) {{", *fault, "}",
    ]
    source, result = b.temp(), b.temp()
    b.lines.append(f"uint64_t {source} = {b.rx(rs, True)};")
    if compare:
        # Rs holds the expected value and receives the old one.
        b.lines += [f"uint64_t {result} = {b.rx(rt, True)};",
                    f'__asm__ volatile("{mnemonic} %{reg}0, %{reg}1, [%2]" : "+r"({source}) : "r"({result}), "r"({h}) : "memory");']
        b.wx(rs, n == 8, source)
    else:
        b.lines += [f"uint64_t {result};",
                    f'__asm__ volatile("{mnemonic} %{reg}1, %{reg}0, [%2]" : "=&r"({result}) : "r"({source}), "r"({h}) : "memory");']
        b.wx(rt, n == 8, result)
    return None


def lower_exclusive(b, w, off):
    """A load- or store-exclusive of one general register, on the host's
    monitor with the gadgets' software record (gadgets/engine/exclusive.inc).
    An unaligned one leaves before it, so the streams raise what the
    architecture asks for."""
    size, L, o0 = w >> 30, bits(w, 22, 22), bits(w, 15, 15)
    rs, rn, rt = bits(w, 20, 16), bits(w, 9, 5), bits(w, 4, 0)
    n = 1 << size
    suffix = {1: "b", 2: "h", 4: "", 8: ""}[n]
    reg = "x" if n == 8 else "w"
    a, e, h = b.temp(), b.temp(), b.temp()
    b.lines.append(f"uint64_t {a} = UML_UNIT_ADDR({b.rx(rn, True, sp=True)});")
    if n > 1:
        b.lines += [f"if (UML_UNLIKELY({a} & {n - 1})) {{",
                    *b.leave(f"base + 0x{off:x}ULL", "UML_UNIT_CONTINUE", b.count), "}"]
    b.lines.append(f"const uml_unit_tlb_entry *{e} = &c->tlb[({a} >> UML_UNIT_PAGE_SHIFT) & UML_UNIT_TLB_MASK];")
    fault = b.fault(off)
    if L:
        mnemonic = ("ldaxr" if o0 else "ldxr") + suffix
        v = b.temp()
        b.lines += [
            f"uint64_t {h};",
            f"if (UML_LIKELY({e}->write_page == ({a} >> UML_UNIT_PAGE_SHIFT))) {h} = {a} + {e}->write_delta;",
            f"else if (({h} = uml_unit_exclusive_load_address(c, {a})) == 0) {{", *fault, "}",
            f"uint64_t {v};",
            f'__asm__ volatile("{mnemonic} %{reg}0, [%1]" : "=r"({v}) : "r"({h}) : "memory");',
            f"s->exclusive_key = {h}; s->exclusive_value = {v};",
        ]
        b.wx(rt, True, v)
        return None
    mnemonic = ("stlxr" if o0 else "stxr") + suffix
    value, status = b.temp(), b.temp()
    b.lines += [
        f"uint64_t {value} = {b.rx(rt, True)};",
        f"uint32_t {status};",
        f"if (UML_LIKELY({e}->write_page == ({a} >> UML_UNIT_PAGE_SHIFT))) {{",
        f"uint64_t {h} = {a} + {e}->write_delta;",
        f'__asm__ volatile("{mnemonic} %w0, %{reg}2, [%1]" : "=&r"({status}) : "r"({h}), "r"({value}) : "memory");',
        f"if (UML_UNLIKELY({status} != 0) && ((s->exclusive_key >> 63) != 0 || c->shadow != 0))",
        f"\t{status} = uml_unit_exclusive_complete(c, {h}, {value}, {n}, {o0});",
        "} else {",
        f"uint64_t {h} = uml_unit_store_address(c, {a});",
        f"if ({h} == 0) {{", *fault, "}",
        f"{status} = uml_unit_exclusive_complete(c, {h}, {value}, {n}, {o0});",
        "}",
        "s->exclusive_key = 0;",
    ]
    b.wx(rs, False, status)
    return None


def lower_pair(b, w, off):
    opc, typ, L = w >> 30, bits(w, 24, 23), bits(w, 22, 22)
    rt2, rn, rt = bits(w, 14, 10), bits(w, 9, 5), bits(w, 4, 0)
    if opc == 3 or (opc == 1 and not L) or (typ == 0 and opc == 1):
        raise Unsupported
    esize = 8 if opc == 2 else 4
    imm = sext(bits(w, 21, 15), 7) * esize
    base_reg = b.rx(rn, True, sp=True)
    if typ == 1:
        address, writeback = base_reg, "POST"
    elif typ in (0, 2):
        address, writeback = f"({base_reg} + {imm & MASK64:#x}ULL)", None
    else:
        address = f"({base_reg} + {imm & MASK64:#x}ULL)"
        writeback = "PRE"
    if writeback is not None and rn != 31 and rn in (rt, rt2):
        raise Unsupported
    if L and rt == rt2:
        raise Unsupported
    a = b.temp()
    b.lines.append(f"uint64_t {a} = {address};")
    t = "uint64_t" if esize == 8 else "uint32_t"
    if L:
        v = b.access("load", a, 2 * esize, f"struct {{ {t} lo, hi; }}", off)
        if opc == 1:
            b.wx(rt, True, f"(uint64_t)(int64_t)(int32_t){v}.lo")
            b.wx(rt2, True, f"(uint64_t)(int64_t)(int32_t){v}.hi")
        else:
            b.wx(rt, True, f"(uint64_t){v}.lo")
            b.wx(rt2, True, f"(uint64_t){v}.hi")
    else:
        pair = b.temp()
        b.lines.append(f"struct {{ {t} lo, hi; }} {pair} = {{ ({t}){b.rx(rt, True)}, ({t}){b.rx(rt2, True)} }};")
        store_pair(b, a, pair, 2 * esize, off)
    if writeback == "PRE":
        b.wx(rn, True, a, sp=True)
    elif writeback == "POST":
        b.wx(rn, True, f"({a} + {imm & MASK64:#x}ULL)", sp=True)
    return None


# ---------------------------------------------------------------- lifting


# (mnemonic, operands) of instruction words, or None for a word the
# disassembler does not know.
DISASSEMBLY = {}


def disassemble(words):
    """Fills DISASSEMBLY for `words` from the host toolchain's disassembler.
    The words are assembled with .inst into an ELF object of their own, so no
    part of the guest's file reaches the disassembler, whatever its sections
    hold."""
    import os
    import tempfile
    words = sorted(set(words) - DISASSEMBLY.keys())
    if not words:
        return
    with tempfile.TemporaryDirectory() as directory:
        source = os.path.join(directory, "words.s")
        object_file = os.path.join(directory, "words.o")
        with open(source, "w") as out:
            out.write(".text\n" + "".join(f".inst {w:#010x}\n" for w in words))
        subprocess.run(["xcrun", "clang", "--target=aarch64-unknown-linux-gnu", "-c", source,
                        "-o", object_file], check=True, capture_output=True)
        text = subprocess.run(["xcrun", "objdump", "-d", "--no-show-raw-insn", object_file],
                              capture_output=True, text=True, check=True).stdout
    for w in words:
        DISASSEMBLY[w] = None
    for line in text.splitlines():
        m = re.match(r"\s*([0-9a-f]+):\s+(\S+)(?:\s+(.*))?$", line)
        if m:
            DISASSEMBLY[words[int(m.group(1), 16) // 4]] = (
                m.group(2), (m.group(3) or "").split("//")[0].strip())


class Lifter:
    def __init__(self, index, path):
        self.index = index
        self.path = path
        # A pack in one file keeps its blocks to that file; one split into
        # several shares them inside the image.
        self.linkage = "static UML_UNIT_CC int"
        self.segments, self.data = read_elf_text(path)
        self.blocks = {}       # start -> rendered C
        # Blocks that leave before their first instruction, which the
        # streams run: they are no entry, or the executor would enter them
        # again at the same PC forever.
        self.empty = set()
        self.references = {}   # leader -> the blocks its block tail-calls
        # leader -> (reads the flags before writing them, writes them, where
        # its flag stores go), for resolve_flags.
        self.flag_facts = {}
        self.leaders = set()
        self.functions = {}    # start -> (start, end)
        self.symbols = []      # (name, start) of functions lifted by symbol
        # Counted blocks add what they retire to the context, for the
        # lockstep checker (unit_check.hpp); others only count back edges.
        self.counted = False

    def name(self, off):
        return block_name(self.index, off)

    def disassembly(self, address):
        """(mnemonic, operands) of the instruction at `address`, or None."""
        w = word_at(self.segments, address)
        if w is None:
            return None
        if w not in DISASSEMBLY:
            disassemble([w])
        return DISASSEMBLY[w]

    def prepare_disassembly(self, ranges):
        """Disassembles every Advanced SIMD and floating-point word of the
        ranges at once, before lowering asks for them one by one."""
        words = set()
        for start, end in ranges:
            for address in range(start, end, 4):
                w = word_at(self.segments, address)
                if w is not None and bits(w, 27, 25) == 0b111:
                    words.add(w)
        disassemble(words)

    def control_of(self, w, off):
        """Decode one instruction for discovery only: (kind, target) or None."""
        scratch = Block(self, off)
        try:
            return ("ok", lower(scratch, w, off))
        except Unsupported:
            return ("unsupported", None)

    def discover(self, entry, start, end):
        work = [entry]
        seen = set()
        while work:
            pc = work.pop()
            if pc in seen or not (start <= pc < end):
                continue
            seen.add(pc)
            self.leaders.add(pc)
            while start <= pc < end:
                w = word_at(self.segments, pc)
                if w is None:
                    break
                status, ctl = self.control_of(w, pc)
                if status == "unsupported" or ctl is None:
                    if status == "unsupported":
                        # The range is one function: what follows an
                        # instruction the streams run is code too.
                        work.append(pc + 4)
                        break
                    pc += 4
                    continue
                kind = ctl[0]
                if kind in ("b", "cond"):
                    work.append(ctl[1])
                if kind == "bl" and start <= ctl[1] < end:
                    work.append(ctl[1])
                # Every instruction after a branch begins a block: the
                # fall-through of a conditional branch and a call's return,
                # and, after an unconditional transfer, the targets of jump
                # tables and the code an exception or a return reaches.
                work.append(pc + 4)
                break

    def lift_block(self, start, end):
        b = Block(self, start)
        pc = start
        while True:
            w = word_at(self.segments, pc) if start <= pc < end else None
            if w is None or (pc != start and pc in self.leaders):
                b.lines += b.goto(pc, backward_check=False) if w is not None else \
                    b.leave(f"base + 0x{pc:x}ULL", "UML_UNIT_CONTINUE", b.count)
                return b
            try:
                ctl = lower(b, w, pc)
            except Unsupported:
                b.lines += b.leave(f"base + 0x{pc:x}ULL", "UML_UNIT_CONTINUE", b.count)
                return b
            b.count += 1
            if ctl is None:
                pc += 4
                continue
            kind = ctl[0]
            if kind == "b":
                b.lines += b.goto(ctl[1])
            elif kind == "cond":
                b.lines.append(f"if ({ctl[2]}) {{")
                b.lines += ["\t" + l for l in b.goto(ctl[1])]
                b.lines.append("}")
                b.lines += b.goto(pc + 4, backward_check=False)
            elif kind == "bl":
                # A call is a jump that sets the link register: the pinned
                # registers travel on, and the RET finds its block again.
                b.wx(30, True, f"(base + {pc + 4:#x}ULL)")
                b.lines += b.goto(ctl[1], backward_check=False, returns_to=pc + 4)
            elif kind in ("br", "blr", "ret"):
                t = b.temp()
                b.lines.append(f"uint64_t {t} = {ctl[1]};")
                if kind == "blr":
                    b.wx(30, True, f"(base + {pc + 4:#x}ULL)")
                b.lines += b.indirect(t)
            elif kind == "svc":
                b.lines += b.leave(f"base + 0x{pc + 4:x}ULL", "UML_UNIT_SYSCALL", b.count)
            return b

    def lift(self, ranges):
        functions = []
        for spec in ranges:
            if spec.startswith("sym:"):
                for name, start, end in function_symbols(self.data, spec[4:]):
                    self.symbols.append((name, start))
                    functions.append((start, end))
                continue
            functions.append(tuple(int(x, 0) for x in spec.split(":")))
        self.prepare_disassembly(functions)
        for start, end in functions:
            self.discover(start, start, end)
            self.functions[start] = (start, end)
        for leader in self.leaders:
            self.blocks[leader] = None
        leaders = sorted(self.leaders)
        for start, end in self.functions.values():
            for leader in leaders[bisect.bisect_left(leaders, start):bisect.bisect_left(leaders, end)]:
                if self.blocks[leader] is None:
                    block = self.lift_block(leader, end)
                    self.blocks[leader] = block.render()
                    self.references[leader] = block.targets
                    self.flag_facts[leader] = (block.flags_loaded, block.flags_dirty,
                                               frozenset(block.flag_exits))
                    if block.count == 0:
                        self.empty.add(leader)
        self.resolve_flags()

    def resolve_flags(self):
        """Drops each flag store whose blocks all write the flags before
        they read them, on every path: flags are live into a block that
        reads them first, or writes none and stores them somewhere live,
        and live wherever the block that runs next is unknown ("*"), not
        lifted, or the executor's. A counted pack keeps every store, since
        the lockstep checker compares the flags at each exit."""
        facts = self.flag_facts
        if self.counted:
            return

        def targets(key):
            if key == "*":
                return None
            return [] if key == "-" else [int(t, 16) for t in key.split(",")]

        live = {l: reads for l, (reads, _, _) in facts.items()}
        callers = {}
        for l, (reads, writes, exits) in facts.items():
            for key in exits:
                ts = targets(key)
                if ts is None or any(t not in facts for t in ts):
                    live[l] = live[l] or not writes
                    continue
                for t in ts:
                    callers.setdefault(t, []).append(l)
        work = [l for l, v in live.items() if v]
        while work:
            t = work.pop()
            for l in callers.get(t, ()):
                if not live[l] and not facts[l][1]:
                    live[l] = True
                    work.append(l)

        def kept(m):
            ts = targets(m.group(1))
            return m.group(2) if ts is None or any(live.get(t, True) for t in ts) else ""
        for l in facts:
            self.blocks[l] = FLAGS_STORE.sub(kept, self.blocks[l])

    def declarations(self):
        return [f"{self.linkage} {self.name(l)}({PARAMS});" for l in sorted(self.blocks)]

    def definitions(self):
        return [self.blocks[l] for l in sorted(self.blocks)]

    def pages(self):
        """(digest, module offset, [block offsets]) of every page with a
        block to enter."""
        by_page = {}
        for l in self.blocks:
            if l not in self.empty:
                by_page.setdefault(l & ~0xfff, []).append(l)
        out = []
        for page, starts in sorted(by_page.items()):
            content = page_bytes(self.segments, self.data, page)
            out.append((page_digest(content), page, sorted(starts)))
        return out


def block_name(index, offset):
    return f"B{index}_{offset:x}"


class Tables:
    """What the pack's tables need of a lifted module: its index, its pages
    (hash, module offset, bytes, block offsets) and its symbols."""

    def __init__(self, lifter):
        self.index = lifter.index
        self.pages = lifter.pages()
        self.symbols = list(lifter.symbols)
        self.counted = lifter.counted


# A split pack's units.h: what every file of it needs, and no block, since a
# file that parsed every block's declaration would cost clang far more than
# its own blocks.
SPLIT_HEADER = ["#pragma once", '#include "uml_unit_pack.h"',
                '#define UML_UNIT_BLOCK __attribute__((visibility("hidden"))) UML_UNIT_CC int',
                '#define UML_UNIT_ENTRIES __attribute__((visibility("hidden"))) extern const uml_unit_entry',
                ""]


def render(modules):
    out = ['#include "uml_unit_pack.h"', ""]
    for _, lifter in modules:
        out += lifter.declarations()
    out.append("")
    for _, lifter in modules:
        out += lifter.definitions()
    out.append("")
    return "\n".join(out + render_tables([(name, Tables(lifter)) for name, lifter in modules]))


# The source a pack file holds at most, which bounds the memory its compiler
# needs (README.md).
CHUNK_BYTES = 1 << 20


def entry_table(index, page, starts, linkage="static const uml_unit_entry"):
    """The entries of the blocks at `starts` of the module page at `page`."""
    return ([f"{linkage} E{index}_{page:x}[] = {{"] +
            [f"\t{{{s - page:#x}, 0, {block_name(index, s)}}}," for s in starts] + ["};"])


def write_blocks(lifter, directory, chunk_bytes=CHUNK_BYTES):
    """A split pack's block files for one module, of about `chunk_bytes` of
    source each, split between pages (a single larger page gets a file of its
    own); each declares the blocks it calls and holds the entry tables of its
    pages. How many files."""
    import os
    files = 0
    part, called, entries, size = [], set(), [], 0

    def flush():
        nonlocal files, part, called, entries, size
        body = (['#include "units.h"', ""] +
                [f"{lifter.linkage} {lifter.name(t)}({PARAMS});" for t in sorted(called)] + [""] +
                part + [""] + entries)
        with open(os.path.join(directory, f"blocks_{lifter.index}_{files}.cpp"), "w") as out:
            out.write("\n".join(body) + "\n")
        files += 1
        part, called, entries, size = [], set(), [], 0

    by_page = {}
    for leader in sorted(lifter.blocks):
        by_page.setdefault(leader & ~0xfff, []).append(leader)
    for page, leaders in sorted(by_page.items()):
        definitions = [lifter.blocks[l] for l in leaders]
        page_size = sum(len(d) + 1 for d in definitions)
        if part and size + page_size > chunk_bytes:
            flush()
        part += definitions
        size += page_size
        for leader in leaders:
            called |= lifter.references[leader]
        starts = [l for l in leaders if l not in lifter.empty]
        if starts:
            entries += entry_table(lifter.index, page, starts, "UML_UNIT_ENTRIES")
    if part:
        flush()
    return files


def write_index(tables, directory):
    """A split pack's `units.h`, and `pages.cpp`, from every module's tables
    (name, Tables)."""
    import os
    with open(os.path.join(directory, "units.h"), "w") as out:
        out.write("\n".join(SPLIT_HEADER) + "\n")
    with open(os.path.join(directory, "pages.cpp"), "w") as out:
        out.write("\n".join(['#include "units.h"', ""] + render_tables(tables, split=True)))


def render_directory(modules, directory, chunk_bytes=CHUNK_BYTES):
    """The pack as `units.h`, the blocks in files of about `chunk_bytes` of
    source each, and `pages.cpp`, so a large pack compiles in parallel."""
    import os
    os.makedirs(directory, exist_ok=True)
    files = sum(write_blocks(lifter, directory, chunk_bytes) for _, lifter in modules)
    write_index([(name, Tables(lifter)) for name, lifter in modules], directory)
    return files + 1


def render_tables(modules, split=False):
    """The pack's tables; a split pack's entry tables are in its block files."""
    out = []
    records = []
    for name, tables in modules:
        for digest, page, starts in tables.pages:
            tag = f"{tables.index}_{page:x}"
            if split:
                out.append(f"UML_UNIT_ENTRIES E{tag}[];")
            else:
                out += entry_table(tables.index, page, starts)
            records.append((digest, page, tag, len(starts), tables.index))
    records.sort()
    out.append("static const uml_unit_page pages[] = {")
    out += [f"\t{{{{{', '.join(f'{b:#04x}' for b in digest)}}}, {page:#x}ULL, E{tag}, {n}, {m}}},"
            for digest, page, tag, n, m in records]
    out.append("};")
    out.append("static const char *const modules[] = {" +
               ", ".join(f'"{name}"' for name, _ in modules) + "};")
    symbols = [(name, start, tables.index) for _, tables in modules for name, start in tables.symbols]
    out.append("static const uml_unit_symbol symbols[] = {")
    out += [f'\t{{"{name}", {start:#x}ULL, {m}, 0}},' for name, start, m in symbols]
    out += ["\t{0, 0, 0, 0},", "};"]
    counted = int(any(tables.counted for _, tables in modules))
    out += [f"static const uml_unit_pack pack = {{pages, sizeof pages / sizeof *pages, modules, "
            f"sizeof modules / sizeof *modules, symbols, {len(symbols)}, {counted}}};",
            "__attribute__((constructor)) static void register_pack(void)",
            "{",
            "\tuml_unit_register_pack(&pack);",
            "}", ""]
    return out


def main():
    args = sys.argv[1:]
    counted = bool(args) and args[0] == "--counted"
    if counted:
        args = args[1:]
    output = args[0]
    modules = []
    for spec in args[1:]:
        name, rest = spec.split("=", 1)
        path, _, ranges = rest.partition("@")
        lifter = Lifter(len(modules), path)
        lifter.counted = counted
        lifter.lift([r for r in ranges.split(",") if r])
        modules.append((name, lifter))
        print(f"{name}: {len(lifter.blocks)} blocks, {len(lifter.pages())} pages")
    open(output, "w").write(render(modules))


if __name__ == "__main__":
    main()
