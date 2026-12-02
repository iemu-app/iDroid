#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Check the host's side of darwinfs's host calls without booting a guest.

os-Darwin/darwinfs.c is built from each checked-out kernel submodule, with the
host-call and darwinfs-call declarations of its os.h, against the canonical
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
import tempfile

import kernel_checkouts

ROOT = Path(__file__).resolve().parents[3]

SOURCE = "arch/um/os-Darwin/darwinfs.c"
HEADER = "arch/um/include/shared/os.h"
BLOCKS = (
    ("/* HOST CALL DECLARATIONS */",
     " * host_call.c: a host call that a host worker makes",
     "long os_host_file_call_run(struct os_host_call *call);"),
    ("/* DARWINFS CALL DECLARATIONS */",
     " * A call of darwinfs (drivers/darwin_fs_kern.c) to the bridge's host",
     "long os_darwinfs_call_run(struct os_host_call *call);"),
)


def run(*args, cwd=None):
    subprocess.run(args, cwd=cwd, check=True, timeout=60)


def materialize(work, checkout):
    """Copy darwinfs.c and return the os.h declarations it needs, by marker."""
    kernel_checkouts.copy(checkout, work, (SOURCE,))
    header = kernel_checkouts.lines(checkout, HEADER)
    return {marker: kernel_checkouts.declarations(header, first_line, last_line)
            for marker, first_line, last_line in BLOCKS}


def main():
    if platform.system() != "Darwin":
        print("darwinfs's host calls are Darwin code; nothing to check here")
        return
    fixtures = Path(__file__).with_name("darwinfs-calls")
    for checkout in kernel_checkouts.checkouts():
        with tempfile.TemporaryDirectory(prefix="uml-darwinfs-calls-") as temporary:
            work = Path(temporary)
            declarations = materialize(work, checkout)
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
    print("darwinfs host calls: every checked-out kernel checked")


if __name__ == "__main__":
    main()
