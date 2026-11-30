#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Check the host's side of darwinfs's host calls without booting a guest.

os-Darwin/darwinfs.c is built as the series leave it, with the host-call and
darwinfs-call declarations the series add to os.h, against the canonical
host-directory bridge header; driver.cpp plays the bridge and checks that
every call reaches its darwin_uml_hfs_* entry with its arguments, that a
lookup reads the extended attribute it names only of a file that is there,
and how a vector read stops at the end of a file or at an error and a vector
write finishes a short write or reports what stopped it.
"""
__import__("sys").dont_write_bytecode = True

from pathlib import Path
import platform
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "kernel/common/tooling"))
import kernel_series  # noqa: E402

SOURCE = "arch/um/os-Darwin/darwinfs.c"
BLOCKS = (
    ("/* HOST CALL DECLARATIONS */",
     " * host_call.c: a host call that a host worker makes",
     "long os_host_file_call_run(struct os_host_call *call);"),
    ("/* DARWINFS CALL DECLARATIONS */",
     " * A call of darwinfs (drivers/darwin_fs_kern.c) to the bridge's host",
     "long os_darwinfs_call_run(struct os_host_call *call);"),
)
LINES = (
    ROOT / "kernel/mainline-6.18/patches/metadata.env",
    ROOT / "kernel/mainline-6.18/slices/x86_64/patches/metadata.env",
)


def run(*args, cwd=None):
    subprocess.run(args, cwd=cwd, check=True, timeout=60)


def materialize(work, line):
    """Write darwinfs.c as the line's series leave it, and return the os.h
    declarations its topics add, by marker."""
    declarations = {}
    for series in kernel_series.check(kernel_series.load_line(line)):
        for patch in series.patches:
            text = patch.read_text(encoding="utf-8")
            if SOURCE in text:
                run("git", "apply", f"--include={SOURCE}", str(patch), cwd=work)
            added = [row[1:] for row in text.splitlines()
                     if row.startswith("+") and not row.startswith("+++")]
            for marker, first_line, last_line in BLOCKS:
                first = next((i for i, row in enumerate(added)
                              if row.startswith(first_line)), None)
                if marker not in declarations and first is not None:
                    end = added.index(last_line)
                    declarations[marker] = "\n".join(added[first - 1:end + 1]) + "\n"
    if len(declarations) != len(BLOCKS) or not (work / SOURCE).is_file():
        raise SystemExit(f"no topic of {line} adds darwinfs's host calls")
    return declarations


def main():
    if platform.system() != "Darwin":
        print("darwinfs's host calls are Darwin code; nothing to check here")
        return
    fixtures = Path(__file__).with_name("darwinfs-calls")
    for line in LINES:
        with tempfile.TemporaryDirectory(prefix="uml-darwinfs-calls-") as temporary:
            work = Path(temporary)
            declarations = materialize(work, line)
            include = work / "include"
            include.mkdir()
            header = (fixtures / "os.h.in").read_text(encoding="utf-8")
            for marker, text in declarations.items():
                header = header.replace(marker + "\n", text)
            (include / "os.h").write_text(header, encoding="utf-8")
            (work / SOURCE).with_name("bridge.h").write_text(
                (fixtures / "bridge.h").read_text(encoding="utf-8"),
                encoding="utf-8")
            abi = ROOT / "kernel/common/abi"
            run("cc", "-std=gnu11", "-Wall", "-Wextra", "-Werror", f"-I{include}",
                f"-I{abi}", "-c", str(work / SOURCE), "-o", str(work / "darwinfs.o"))
            run("c++", "-std=c++20", "-Wall", "-Wextra", "-Werror", f"-I{include}",
                f"-I{abi}", str(fixtures / "driver.cpp"), str(work / "darwinfs.o"),
                "-o", str(work / "check"))
            run(str(work / "check"))
    print("darwinfs host calls: every line checked")


if __name__ == "__main__":
    main()
