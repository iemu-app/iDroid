# arm64 ahead-of-time translation

A translation pack holds A64 blocks that the [JIT](../jit/README.md)'s
compiler translated ahead of time, on the Mac, from a guest coverage
recording, so that an application whose runtime may not create executable
memory still runs them natively. It is part of the arm64 JIT: the
[gadget engine](../gadgets/README.md) includes none of it.

## Ownership

| Path | Role |
| --- | --- |
| `aot_pack.hpp` | The pack format and its block key. |
| `aot_translate.cpp` | `uml-aot-translate`, the host tool that writes a pack. |
| `aot_runtime.*` | Finding a block in the installed pack. |

## Contracts

- A recorded block is compiled as the JIT's blocks that begin in it, since
  the JIT's end at a conditional branch, each position independent and with
  table links ([JIT](../jit/README.md#position-independent-translations)),
  recording its direct stores as a tracked translation does, once for every
  low 12 bits of PC it ran at, for one translation mode, top-byte ignore or
  not, and for the virtual CPU that an engine of the host the tool runs on
  presents to the guest: the JIT's, the gadget engine's, or what both
  implement, which a run that combines them presents. The pack holds no
  relocation and no host address: its code calls host routines through the
  chain state's table and links through the executor's link targets. An
  exclusive that the block cannot run as one native interval, on the host's
  monitor, is left to its executor (`JitCompiler::set_defer_exclusives`),
  since the semantic helper's software reservation is one the gadget
  engine's stores never end.
- The pack records that virtual CPU, by default the part of the gadget
  engine's that every supported iOS device has, and an executor of another
  profile never runs it: the JIT's lowering depends on the profile. A runtime
  on a host that has all of it presents it to the guest from every engine
  (`guest_host_capabilities`), so the pack runs on any such device.
- A block is found by its guest words and its PC's low bits, never by its
  address, and is the block only when every one of its words matches what the
  executor fetched; the JIT's cache then keeps and revalidates it as any
  other translation. The executor enters it through the pack's enter routine,
  the blocks' one shared external prologue.
- A process runs the `uml_aot_pack` symbol linked into it, or else that of the
  application's `TranslationPack` framework, or else that of the image
  `UML_AOT_PACK` names, which reports its lookups as the process runs.
  `Kernarium/scripts/package-ios-translation-pack.sh` packages a pack as that
  framework, and Andarium embeds it on the device when it is packaged.
  The JIT executor looks a block up there before it compiles one, and runs it
  as a tracked translation whose ranges count only when the publication
  tracks.
- With a pack, the gadget engine runs each block the pack holds on a JIT
  executor that compiles nothing and holds no executable memory
  (`JitExecutor::PackOnly`), and every other itself: that executor declines
  what it would have to compile, and an exclusive a block left, leaving the
  CPU as it was, and remembers the words the pack lacks. The gadget engine
  is asked only for what the pack declines, so its links to the pack's
  blocks stay unlinked and return to the composer (`cpu/engine_factory.cpp`).
  The composer keeps one of the two in the guest's execution context at a
  time, leaving one before it enters the other, and gives each its own guest
  memory. A PC the pack declined goes to the gadget engine from then on,
  unless it declined only that time: a fetch fault, or an exclusive left to
  the gadget engine.
- A pack belongs to the guest code it was recorded from: the coverage
  recording (`DARWIN_UML_GUEST_COVERAGE`, `tests/perf/locate_guest_coverage.py`)
  is made again whenever that code changes.

## Build and test

```sh
cmake --build --preset unit-test-binaries
ctest --test-dir .build/presets/macos-unit -R '^arm64-instruction-corpus-aot-pack$'
```

`arm64-instruction-corpus-aot-pack` translates the blocks the
[instruction corpus](../../../../tests/unit/arm64/corpus/README.md)'s gadget
lane runs into a pack, and its JIT lane must find most of its blocks there and
pass every case; `arm64-instruction-corpus-packed-gadgets` runs its gadget
lane on the gadget engine with that pack.
