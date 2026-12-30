#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Check that an iOS product carries no JIT engine and no way to ask for one.

The AltStore PAL build of Andarium (Andarium/README.md#configurations) embeds
the Android runtime that was built without the arm64 JIT engine
(UML_ARM64_JIT=OFF), and its application is compiled without the address that
asks StikDebug for the JIT (NO_JIT, which an archive must also give its Swift
packages). Every Mach-O binary of the product must:

  - name nothing of the engine or of the owner of executable memory
    (uml::cpu::arm64::JitExecutor, uml::cpu::arm64::jit,
    uml::cpu::jit_memory), nor the system's calls that open a JIT mapping for
    writing (pthread_jit_write_protect_np, pthread_jit_write_with_callback_np);
  - hold none of the engine's messages and no StikDebug address, which a
    stripped binary would still have.

The Linux kernel in the runtime has symbols and messages of its own about BPF's
JIT, which are not the engine's, and the loader of that kernel, whose code is
signed with the framework, calls sys_icache_invalidate on it.
"""

from __future__ import annotations

__import__("sys").dont_write_bytecode = True

import argparse
import re
import subprocess
import sys
from pathlib import Path

MAGICS = tuple(
    bytes.fromhex(magic)
    for magic in (
        "feedfacf",
        "cffaedfe",
        "feedface",
        "cefaedfe",
        "cafebabe",
        "bebafeca",
        "cafebabf",
        "bfbafeca",
    )
)
SYMBOL = re.compile(
    r"N3uml3cpu(5arm64(11JitExecutor|3jit[0-9L])|10jit_memory)"
    r"|^_pthread_jit_write_(protect|with_callback)_np$"
)
MESSAGES = (
    b"JIT block-link table is too large",
    b"Kernarium: JIT memory",
    b"stikdebug://",
    b"://enable-jit?",
)
NM_TIMEOUT_SECONDS = 300


def binaries(root: Path) -> list[Path]:
    found = []
    for path in [root] if root.is_file() else sorted(root.rglob("*")):
        if path.is_symlink() or not path.is_file():
            continue
        with path.open("rb") as handle:
            if handle.read(4) in MAGICS:
                found.append(path)
    return found


def problems(path: Path, nm: list[str]) -> list[str]:
    listed = subprocess.run(
        [*nm, "--arch=all", "-a", "-P", str(path)],
        check=False,
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        errors="replace",
        timeout=NM_TIMEOUT_SECONDS,
    )
    if listed.returncode != 0:
        return [f"{path}: nm failed: {listed.stderr.strip()}"]
    names = [row[0] for row in map(str.split, listed.stdout.splitlines()) if row]
    symbols = [name for name in names if SYMBOL.search(name)]
    found = []
    if symbols:
        found.append(f"{path}: names {len(symbols)} symbol(s) of the JIT, first {symbols[0]}")
    contents = path.read_bytes()
    found += [f"{path}: holds {text.decode()!r}" for text in MESSAGES if text in contents]
    return found


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--nm", default="xcrun nm", help="nm command that lists Mach-O files")
    parser.add_argument("paths", nargs="+", type=Path)
    arguments = parser.parse_args()
    checked = 0
    failures = []
    for root in arguments.paths:
        found = binaries(root) if root.exists() else []
        if not found:
            failures.append(f"{root}: holds no Mach-O binary")
        checked += len(found)
        for path in found:
            failures += problems(path, arguments.nm.split())
    if failures:
        print("\n".join(failures), file=sys.stderr)
        return 1
    print(f"{checked} binaries carry no JIT engine")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
