#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Exercise the Darwin kernel's host workers without booting a guest.

The workers (os-Darwin/host_call.c) are built from each checked-out kernel
submodule, with the host-call declarations of its os.h in front, and driver.cpp
plays the kernel: it queues calls, raises nothing itself, and checks the order
calls start in, the hand-over of a call whose caller spins, the completion list
and vector, the drain a suspend waits on, and the stop at the run's end.
"""
__import__("sys").dont_write_bytecode = True

from pathlib import Path
import platform
import subprocess
import tempfile

import kernel_checkouts

SOURCE = "arch/um/os-Darwin/host_call.c"
HEADER = "arch/um/include/shared/os.h"
DECLARATIONS_FIRST = " * host_call.c: a host call that a host worker makes"
DECLARATIONS_LAST = "long os_host_file_call_run(struct os_host_call *call);"


def run(*args, cwd=None):
    subprocess.run(args, cwd=cwd, check=True, timeout=60)


def materialize(work, checkout):
    """Copy host_call.c and return the host-call declarations of os.h."""
    kernel_checkouts.copy(checkout, work, (SOURCE,))
    return kernel_checkouts.declarations(
        kernel_checkouts.lines(checkout, HEADER), DECLARATIONS_FIRST, DECLARATIONS_LAST)


def main():
    if platform.system() != "Darwin":
        print("the host workers are Darwin code; nothing to check here")
        return
    fixtures = Path(__file__).with_name("host-calls")
    for checkout in kernel_checkouts.checkouts():
        with tempfile.TemporaryDirectory(prefix="uml-host-calls-") as temporary:
            work = Path(temporary)
            declarations = materialize(work, checkout)
            include = work / "include"
            include.mkdir()
            (include / "os.h").write_text(
                (fixtures / "os.h.in").read_text(encoding="utf-8").replace(
                    "/* HOST CALL DECLARATIONS */\n", declarations),
                encoding="utf-8")
            run("cc", "-std=gnu11", "-Wall", "-Wextra", "-Werror", f"-I{include}",
                "-c", str(work / SOURCE), "-o", str(work / "host_call.o"))
            run("c++", "-std=c++20", "-Wall", "-Wextra", "-Werror", f"-I{include}",
                str(fixtures / "driver.cpp"), str(work / "host_call.o"),
                "-o", str(work / "check"))
            run(str(work / "check"))


if __name__ == "__main__":
    main()
