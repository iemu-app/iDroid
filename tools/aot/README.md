# AOT rewriter

Build tool for the ahead-of-time component (`darwin/cpu/arm64/aot`). It
unpacks the partitions of an accepted Android release and rewrites the arm64
libraries named by [`libraries.txt`](libraries.txt) and the release's boot
image into one position-independent blob (`rewrite.py`), which
`darwin/cpu/arm64/aot/CMakeLists.txt` wraps in the signed
`UmlArm64Aot.framework`. The contract is in
[`docs/architecture.md`](../../docs/architecture.md#ahead-of-time-code); the
blob and the framework are generated and never committed.

- `release_artifact.py` builds the blob of an installed release into an
  artifact directory (`blob.bin`, `manifest.json`, `licences.json` and
  `artifact.json`, which binds them to the release ID, its manifest and its
  system partition, and records the SHA-256 of every file the rewrite is a
  function of), verifies one (`verify`, against a release with `--release`,
  against the descriptor with `--accepted`), prints the descriptor that accepts
  it (`describe`, with `--archives yes` once the archive configurations may
  carry it) and installs it below `.build/android/aot`
  (`install-release.py --aot-artifact` does the same with the release). A
  product build wraps the accepted artifact, or the one `UML_AOT_ARTIFACT`
  names, and checks it again at build time; a tree whose tools differ from the
  artifact's fails the check.

- `elf64.py` reads program headers and function ranges (`.eh_frame`, `.plt`
  and `.iplt`, and for a library that has unwind tables the sized function
  symbols of `.symtab`, `.dynsym` and `.gnu_debugdata`, which add the
  assembly the tables omit; for an OAT file, which has no unwind table, the
  function symbols of its `.gnu_debugdata`).
- `a64decode.py` identifies an instruction exactly from
  `tests/unit/arm64/a64_instruction_decode_partitions.tsv`.
- `asm.py` encodes the words the rewriter emits and resolves labels.
- `rewrite.py` classifies each word of each function (inline or step), emits
  the code, the per-instruction entry table, the SHA-256 of each text page
  (what binds the code to the guest bytes), the page digests and the digest
  hash. Every instruction it does not inline is left to the engine, so it
  never refuses for correctness.

- `coverage.py` lists the methods of a `partial` entry of `libraries.txt`
  (the system server's, the system UI's and the framework boot image's OAT
  files, each too large to rewrite whole): the methods a boot ran in the
  gadget engine, from a `DARWIN_UML_GUEST_COVERAGE` recording that
  `tests/perf/locate_guest_coverage.py --ranges` placed in the files
  `android/lineage-24/tools/extract-release-files.py --all-code` extracted.
  The lists, `coverage/<file name>.txt`, hold a digest of each method's
  symbol name, so a release that recompiles a file keeps its list; the
  rewriter emits only those methods, and a branch to any other leaves for
  the engine. Make them again when the code a boot runs changes, and then
  the boot image's listing of its profile-only jars
  (`android/lineage-24/tools/boot-image-methods.py`), which compiles exactly
  the methods these lists name for those jars' files.
  `carry_coverage.py` carries a list across a rename of the code's package,
  from the file the list was made from.
- `crossing.py` lists the load and store sites a boot stepped most, nearly all
  of them accesses that cross a page: `crossing.py REPORT LIBRARIES_TXT...`
  reads the `step` lines of diagnostics boots' reports
  (`DARWIN_UML_AOT_REPORT`), each with the `libraries.txt` its build wrote
  beside the blob, and writes `crossing.txt` (guest path, address and
  instruction word a site). At each listed site whose word is the library's,
  the rewriter adds a path that moves the access's bytes through a buffer in
  the frame with the engine's transfer, so a crossing completes in rewritten
  code; a site whose word differs is ignored, so the list never names a wrong
  instruction. Make it again from a diagnostics boot of each new release.
- `extract_image.py` unpacks the partitions and APEX payloads the libraries
  come from (an APEX by the name it is mounted under, from the system
  partition or else the vendor partition), and checks the release's seeds
  (`--seeds`) against its manifest; `licences.py` records, per library, the notice the image itself
  states (generated beside the framework, not tracked).
- `fixture.py` writes the small libraries of the differential test (a
  diagnostics build only): page-edge branches, loops that update one cell,
  and one function per instruction form; and a file shaped like an OAT file
  (no unwind table, symbols in `.gnu_debugdata`, methods that touch, direct
  branches that reach below the library).

Boot code: every `boot*.oat` of the release that has an executable segment is
translated whole, with no profile (an OAT file with no compiled method has no
code and is listed in the manifest's `skipped`). A `--library` path may end in
a pattern, which names every file it matches in name order. Every component of
a `--library` path, a directory before the last one as well, is resolved inside
the image as the guest would resolve it (an absolute link from the image's root,
`..` stopping there); a link never reaches a host file outside the unpacked
image. A named file that is not a regular file of the image is refused, and a
match that is not is listed in `skipped`. The list names A64 code only: an
image with 32-bit applications also holds Arm ELF32 libraries (`lib/`),
executables (`app_process32`, the bootstrap `linker`) and an `arm` boot image,
which it never names, so they stay out of the blob. An AArch32 task never
enters rewritten code (`run_aarch32`): the engine runs all 32-bit code. The OAT files of
one boot image are mapped next to each other and call each other by direct
branches, so a branch from a later file into an earlier one reaches below the
library's own first byte. A direct branch to a target outside the library's
text forms the target as a full address and goes through the cross-library
lookup (below), paying the budget an indirect branch pays; a target that no
verified library of the address space holds leaves by the absolute branch
exit. A target inside the text that no rewritten function covers leaves by
the branch exit.

Seeds: a `seed` entry is a pattern over the guest paths of the release's
[seeds](../../docs/android-seeds.md), the files the host places in `/data`,
whose components may each hold a `*`; it names every file of the seeds it
matches that has executable code, rewritten whole. The rewriter reads them where
the release keeps them (`seeds/files`, mounted at `/data`), skips a match whose
bytes a listed library or an earlier match already has, and records in
`licences.json` the license and notice text the release acknowledges a file's
seed by (`seeds/notices.json`; the image's notice does not list seeds), with
where a copyleft seed's source is. The list names the seeds' native libraries; a seed's odex, compiled
`speed`, is too large to rewrite whole (a unit past a branch's reach), and a
partial entry, whose method list is named by file name, cannot tell one seed's
`base.odex` from another's. The artifact binds the release's seeds (`seeds_manifest_sha256` in
`artifact.json`, schema 2), so other seeds are another release.

One path names one distinct file. A unit binds by the content of its pages,
so it serves every identical copy that another APEX or partition ships; the
build refuses a path listed twice, and two paths whose files are the same
bytes.

Tools: building an artifact, or a generating build (`UML_AOT_IMAGE`), needs a
Python 3 and an `fsck.erofs` that decodes Zstandard (`UML_AOT_FSCK_EROFS`,
`--fsck-erofs`), as the Android build produces; wrapping one needs neither. The
Homebrew `erofs-utils` is built without libzstd and cannot read the release
(CMake fails the configure step when the tool's `--help` does not list
`zstd`).

The blob's magic names its layout and the word after it the layout's version.
A change a runtime built for the old layout would misread changes the magic; an
addition it can ignore raises the version (`BLOB_VERSION`), and a runtime
accepts any version at or above the one it was built for. The header names the
release the blob was made from: its ID (offset 0x30), the SHA-256 of its
release manifest (0x90) and the SHA-256 of its system partition (0xB0), which
the runtime compares with the release it boots (version 3); `verify` holds all
three to `artifact.json`. Version 4, with the magic `UMLAOT1I`, is code that
reads the host's remembered cross-library lookups itself (below), 4,096 of
them a table, asks the host whether to go on before it leaves at a spent
budget (`CrossTable::poll`), runs single-register exclusive loads and
stores on the engine's software monitor (`exclusive_key`, `exclusive_value`),
and runs SHA512H, SHA512H2, SHA512SU0 and SHA512SU1 as the host's own
instruction when the executor's host profile has FEAT_SHA512
(`CrossTable::host_features`) and steps them otherwise; the sites
`crossing.txt` lists call the engine's transfer (`CrossTable::transfer`)
from a 32-byte buffer in the entry's frame.

The entry table holds 16 bits per source word (the offset of the word's native
code, in words, from its page's anchor) and one signed 32-bit anchor per text
page, half the bytes of a 32-bit entry per word. An indirect branch and a refill spend four words more to reach the
native code than a table of 32-bit entries would. A page that holds the end of
a function of 32 KiB or more (its out-of-line stubs follow it, so its entries
can lie further apart than 16 bits reach) is a row of branches, one per word,
instead of entries. A library whose table cannot be formed (a page whose
entries are still further apart, or more than 32 MiB of text) is not in the
blob: the engine runs it, the manifest's `refused` lists it, and the
diagnostics report counts it (`libraries_refused`, from the header;
`BLOB_VERSION` 2 or later).

An indirect branch to another library, and a direct branch out of the library's
text, reads the host's cross table first: 4,096 remembered lookups, two in
each set, the set chosen by bits 2 to 12 of the target XOR bits 15 to 25, each
holding the target XOR the table's version << 48 as its key, the native code,
the target instance's entry and its target page's state byte, or no native
code when no instance of the table holds the target (none covers it, or its
library has no code there). A hit whose page state is set goes on in the other
library without saving a register, and a hit with no native code leaves at the
branch; a miss saves the host ABI's caller-saved state and asks the host,
which fills the set's first slot and moves what it held to the second. The
host finds the instance in the table's entries, at most 128 of them (an
instance past them is left to the engine), sorted by address: a guess per 256
KiB of address names the entry that last answered there, and a binary search
answers when the guess is wrong. Every guess is checked against its entry, and
a table whose entries overlap or are empty is scanned in order, so the answer
is the first entry of the table that holds the target whatever the guess was.
The generated code reads none of the entries but the one it is answered with.
Each executor thread's binder
keeps a table for each of the last four address spaces it ran, so a switch
between them keeps their remembered lookups; it builds an address space's table
again, starting a new version, when one of its instances is made, replaced or
poisoned or its code changes, and clears a table's slots once every 65,536
versions, so a key never outlives its entries.

`UML_AOT_INSTANCE_CAPACITY` (a CMake cache value, 2048 by default) is the
number of library instances each executor thread's binder holds before it
replaces the oldest. The binder's tables (the instances, their index and 8
page-state slots an instance) are one mapping of fresh pages, so a place
nothing has used is not held in memory; an instance also holds one byte per
text page of its library. The blob does not depend on the capacity.

Entry points: `ctest -R '^arm64-aot-tools$'` for the encoders, decoder and
assembler, and `ctest -R '^arm64-aot-differential$'` (a configuration with
`UML_AOT_DIAGNOSTICS=ON`) for the rewritten libraries against the gadget
engine.

Licence: the tool is GPL-2.0-or-later. The libraries it rewrites keep their
own licences, and each artifact's `licences.json` records the notice every
library states in the image.
