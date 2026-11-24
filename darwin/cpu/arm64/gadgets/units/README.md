# arm64 lifted units

A unit pack is guest A64 code of the system image lifted ahead of time to
C++ by `lift_a64.py` and compiled into the application, which the gadget
executor runs natively in place of streams. Only code the guest installs on
its own, which no pack holds, stays on streams. The pack is ordinary signed
code of the image; nothing is generated or published at run time.

## Ownership

| Path | Role |
| --- | --- |
| `uml_units.h` | The interface between generated blocks and the executor. |
| `unit_stubs.S` | The slow paths of accesses and indirect branches, which keep every register. |
| `uml_unit_pack.h` | A pack's tables: its pages, their blocks and its modules. |
| `lift_a64.py` | Lifts ELF functions to a pack. |
| `pack_from_coverage.py` | Lifts a coverage recording's ranges to a split pack, in parallel. |
| `build_release_pack.py` | Builds a release's pack from a coverage recording. |
| `unit_runtime.*` | Finds a block for a guest PC, and the slow paths. |
| `unit_check.*` | The lockstep checker against the gadgets. |

## Contracts

- `GadgetExecutor::run_block` asks the runtime before its cache, for a task
  with top-byte ignore on, which every pack is lifted for. A block runs only
  from a guest code page whose SHA-256 is a pack page's (the pack keeps the
  digest, not the page); the match is
  kept per static-MMU code-page identity and version, so a write that changes
  the page matches it again, and per guest page in each executor while the
  same code page, at the same version, is mapped there. Each matched page
  keeps a bit per instruction slot a block begins at, so a PC no block begins
  at costs no search.
- Every block takes the context, the TLB, its module's load address, a
  budget, the guest registers `lift_a64.py` pins (`PINNED`, in the order of
  `UML_UNIT_PARAMS`) and one word for its exit, as `preserve_none` arguments,
  and passes them on to the next block with a tail call, so the pinned
  registers stay in host registers along a chain of blocks. The other
  general registers, the vector registers and NZCV live in CpuState: a block
  loads what it reads and stores what it wrote before it passes on, and an
  exit stores the pinned ones, so CpuState is complete whenever a unit
  leaves. A block that touches a vector register loads a deferred
  register file and marks it dirty, and one that runs an Advanced SIMD or
  floating-point instruction installs the guest's FP environment, both as
  the gadgets do; the run loop's boundary restores the host's. An
  instruction the lifter does not lower ends its block, which leaves with PC
  at it, so the streams run it. A block that would leave at its first
  instruction is no entry, and a unit that leaves where it was entered
  without retiring anything hands that instruction to the streams, or the
  executor would enter it again forever. A stream translated on a page of
  the pack ends before the next instruction a block begins at, so that its
  link there leaves to `run_block` and the unit rather than running lifted
  code itself.
- An Advanced SIMD or floating-point data-processing instruction runs as the
  host's own: `lift_a64.py` takes its text from the host toolchain's
  disassembler, on an object of its own that holds the instruction words
  alone, and makes every register an asm operand.
- Memory goes through the executor's TLB with the gadgets' probe (indexed by
  the page of the first byte, keyed by the page of the last). A miss, a
  crossing and a fault go through `Tlb::translate`, every page before any byte
  moves, so a fault leaves memory unchanged and reports as a stream's does.
  An access of 1 to 8 or of 16 bytes misses to a stub of `unit_stubs.S`,
  which a block enters by a branch rather than a call, so it saves no link
  register and builds no frame; the stub keeps every other register. Larger
  accesses call the runtime.
  A CPY, CPYF or SET stage runs in the runtime on CpuState with the gadgets'
  own formatting and transfer (`cpu/arm64/detail/memory_copy_set.hpp`).
- A block's accesses at constant offsets from the SP it was entered with,
  within `STACK_WINDOW_BYTES` of each other, form its stack window: on entry
  it checks that the TLB holds the window's one page (for writing if it
  stores there) and then makes them as plain host accesses. A block whose
  window the TLB lacks leaves before its first instruction, which hands it to
  the streams.
- A block leaves with CpuState complete: `CONTINUE` at a target the pack
  lacks or at the back edge or indirect transfer that spends the budget the
  executor gave, `SYSCALL` with PC past the SVC, `FAULT` with PC at the
  instruction. Units count no instructions, unless lifted with `--counted`
  for the lockstep checker, which needs that count and leaves a pack without
  it to the streams.
- A load- or store-exclusive runs on the host's monitor with the gadgets'
  software record, and a unit entered with a live record marks it as a
  program's entry does (`gadgets/engine/exclusive.inc`), so an exclusive pair
  split between a unit and a stream completes either way. An LSE atomic
  (LD<op>, ST<op>, SWP, CAS) runs as the host's own on the translated
  address, which must be writable as for a store. Under the checker,
  whose copies no one else writes, a store-exclusive the host's monitor lost
  always completes in software.
- BL sets the link register and jumps to the lifted block; RET, BR and BLR
  go on at the block their target begins, if any, and otherwise leave,
  through one dispatch per pack file (`uml_unit_dispatch`). Each
  executor keeps the targets it has looked up for the address space as it is
  (`uml_unit_target_block`), and a miss goes to a stub as an access's does: a
  change of the mappings forgets them, and a change of code only those whose
  page no longer matches. A range lifted as
  one function has a block at every instruction after a branch, which covers
  jump tables and return addresses.
- Only the page a unit is entered on is matched: a block that runs on into
  the next page relies on both coming from one mapping of the module's file.

## Build and test

`UML_ARM64_UNIT_PACK` names a pack's source, or a directory of the files
`pack_from_coverage.py` writes, which the Android launcher links. Those files
hold about 1 MiB of source each and declare only the blocks they call, since
a declaration of every block of a pack costs each compiler gigabytes, and
Ninja compiles `UML_ARM64_UNIT_PACK_JOBS` of them at once, one per 4 GiB of
the host's memory by default, so a pack build cannot exhaust the host; run a
long one under `scripts/memory_guard.py`, which stops it if free memory still
runs low. A pack is
built from a release and a `DARWIN_UML_GUEST_COVERAGE` recording of a run of
it with the units off, since a recording sees only what the gadgets
translate: `tests/perf/android_launch_suite.py --env
DARWIN_UML_GUEST_COVERAGE=PATH --env DARWIN_UML_UNITS=0`, for one, with a
scenario that compiles an application (`android_scenarios/readyou-compile.json`)
so that dex2oat and its compiler are covered.

```sh
python3 darwin/cpu/arm64/gadgets/units/build_release_pack.py RELEASE COVERAGE WORKDIR
```

It extracts the release's code with
`android/lineage-24/tools/extract-release-files.py`, places the recording in
it with `tests/perf/locate_guest_coverage.py`, and lifts the covered ranges
to `WORKDIR/pack`, whose `pack.json` names the release, the ranges and each
module's digest. `DARWIN_UML_UNITS=0` turns a linked pack off, and
`DARWIN_UML_UNITS_RANGE=FIRST-END` (hexadecimal module offsets) enters only
the blocks that begin in that range, to bisect a pack.

`DARWIN_UML_UNITS_CHECK=PATH` checks every unit entry of a pack lifted with
`--counted` (`pack_from_coverage.py --counted`) against the gadgets and
appends what differs to PATH (`unit_check.hpp`); boot the guest with one
vCPU for it, since the comparison assumes no other writer.

```sh
ctest --test-dir .build/presets/macos-unit -R '^arm64-units-'
```

`arm64-units-differential` lifts a guest build of
`tests/unit/arm64/units_guest_functions.cpp` and compares every function
with the native build of the same source. `arm64-units-check` runs
hand-written units in the executor: the checker's report and the hand-over
of a unit that retires nothing. The tooling test `arm64-unit-pack` runs the
recording-to-pack steps on a synthetic library.
