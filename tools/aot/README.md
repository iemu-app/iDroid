# AOT rewriter

Build tool for the ahead-of-time component (`darwin/cpu/arm64/aot`). It
unpacks the partitions of an accepted Android release and rewrites the arm64
libraries named by [`libraries.txt`](libraries.txt) and the release's boot
image into one position-independent blob (`rewrite.py`), which
`darwin/cpu/arm64/aot/CMakeLists.txt` wraps in the signed
`UmlArm64Aot.framework`. The contract is in
[`docs/architecture.md`](../../docs/architecture.md#ahead-of-time-code); the
blob and the framework are generated and never committed.

`release_artifact.py` builds, verifies, describes, and installs release
artifacts under `.build/android/aot` (`install-release.py --aot-artifact` does
the same with a release); its docstring and `--help` own the artifact layout
and subcommands. A product build wraps the accepted artifact (or
`UML_AOT_ARTIFACT`) and re-verifies it against the tree's tool inputs and blob
layout at build time.

- Every instruction `rewrite.py` does not inline falls back to the engine, so
  it never refuses for correctness; a library it refuses is left to the engine.
- Unsized assembly in ELF text can gain entries through defined function
  symbols, verified CFI stubs, or direct edges from known code. The rewriter
  follows instruction flow and treats the word after a call as code, while
  respecting data mappings and literal loads.
  The manifest records omitted text ranges and reasons. Indirect targets
  without entries run in the engine.
- Paths in `--library` resolve strictly inside the unpacked image root; a path
  listed twice or two paths with identical bytes are refused because units bind
  by page content.
- A `partial` entry of the list rewrites one file for the methods its list,
  `coverage/<file name>.txt`, names, and a branch to any other method leaves
  for the engine; it is for an OAT file whose whole unit would be beyond the
  reach of a branch. A partial entry takes its file from the `boot` pattern,
  and a file a `library` entry names as well is refused. `coverage.py` makes a
  list from a guest coverage recording (`DARWIN_UML_GUEST_COVERAGE`) that
  `tests/perf/locate_guest_coverage.py --ranges` placed in the files
  `android/lineage-24/tools/extract-release-files.py --all-code` extracted:
  a digest of each covered method's symbol name in `.gnu_debugdata`, so a
  recompiled file keeps its list and a renamed method drops out of it.
  `carry_coverage.py` carries a list across a package rename. The lists are
  generator inputs of the artifact, and
  `android/lineage-24/tools/boot-image-methods.py` compiles the boot image's
  profile-only jars for the methods they name; make both again when the code
  a boot runs changes.
- A `seed` entry is a pattern over the guest paths of the release's
  [seeds](../../docs/android-seeds.md), the files the host places in `/data`,
  each component of which may hold a `*`: every matching seed file with
  executable code is rewritten whole, read where the release keeps it
  (`seeds/files`), unless a listed library or an earlier match has the same
  bytes. `licences.json` records the licence and notice the release
  acknowledges the file's seed by (`seeds/notices.json`), and `artifact.json`
  binds the release's seeds (`seeds_manifest_sha256`). The list names the
  seeds' native libraries only: a seed's odex is compiled `speed`, too large
  to rewrite whole, and a method list named by file name cannot tell one
  seed's `base.odex` from another's.
- Both engines require host `FEAT_DotProd` and `FEAT_SHA512` for the
  accepted AOT artifact.
- The blob magic identifies incompatible changes to the layout or host
  requirements. The runtime accepts version 3 with the legacy magic and
  version 4 or newer with the current magic. A blob older than version 5
  executes XPACLRI as a no-op.
  `rewrite.py`, `release_artifact.py`, and `aot_runtime.hpp` own the binary
  layout; `UML_AOT_INSTANCE_CAPACITY` (a CMake cache value) sizes the runtime's
  library instances and does not affect the blob.
- `extract_image.py` unpacks the partitions and APEX payloads (an APEX by its
  mount name, from the system partition or else the vendor partition) and
  checks the release's seeds (`--seeds`) against its manifest.
- The list names A64 code only: 32-bit libraries, executables and the `arm`
  boot image of an image with 32-bit applications stay out of the blob, and an
  AArch32 task never enters rewritten code (`run_aarch32`).

Tools: building an artifact, or a generating build (`UML_AOT_IMAGE`), needs a
Python 3 and an `fsck.erofs` that decodes Zstandard (`UML_AOT_FSCK_EROFS`,
`--fsck-erofs`), as the Android build produces. Wrapping an artifact with
`UML_AOT_GUEST_RELEASE` also requires `UML_AOT_FSCK_EROFS`. The
Homebrew `erofs-utils` is built without libzstd and cannot read the release
(CMake fails the configure step when the tool's `--help` does not list
`zstd`).

Entry points are `ctest -R '^arm64-aot-tools$'` for the encoders, decoder and
assembler, and `ctest -R '^arm64-aot-differential(-jit)?$'` (a configuration with
`UML_AOT_DIAGNOSTICS=ON`) for gadget and JIT differential execution.
`UML_AOT_TEST_FIXTURES=ON` limits a diagnostics unit build to the synthetic libraries.

Before acceptance, set `UML_AOT_ARTIFACT` and `UML_AOT_GUEST_RELEASE` and
require both AOT guest workload rows to report qualification on a host without
FEAT_I8MM. When a clip or codec changes, use the image diagnostics build on a
host without FEAT_I8MM to verify that each clip still enters a DotProd counterpart.

Licence: the tool is GPL-2.0-or-later. The libraries it rewrites keep their
own licences, and each artifact's `licences.json` records the notice every
library states in the image.
