#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Exercise the Darwin IRQ backend each kernel ships, without booting a guest.

The backend is built from each checked-out kernel submodule, so every commit
that changes it is tested too.
"""

__import__("sys").dont_write_bytecode = True

from pathlib import Path
import platform
import subprocess
import tempfile

import kernel_checkouts

# The backend and its private header. Several topics change them.
FILES = ("arch/um/os-Darwin/irq.c", "arch/um/os-Darwin/irq.h")


def run(*args, cwd=None):
    subprocess.run(args, cwd=cwd, check=True, timeout=30)


def main():
    if platform.system() != "Darwin":
        print("Darwin kqueue regression is only applicable on macOS")
        return
    fixtures = Path(__file__).with_name("irq-edge")
    for checkout in kernel_checkouts.checkouts():
        with tempfile.TemporaryDirectory(prefix="uml-irq-edge-") as temporary:
            work = Path(temporary)
            kernel_checkouts.copy(checkout, work, FILES)
            source = work / FILES[0]
            run(
                "cc",
                "-std=gnu11",
                "-Wall",
                "-Wextra",
                "-Werror",
                f"-I{fixtures}",
                "-c",
                str(source),
                "-o",
                str(work / "irq.o"),
            )
            run(
                "c++",
                "-std=c++20",
                "-Wall",
                "-Wextra",
                "-Werror",
                f"-I{source.parent}",
                str(fixtures / "driver.cpp"),
                str(work / "irq.o"),
                "-o",
                str(work / "check"),
            )
            run(str(work / "check"))


if __name__ == "__main__":
    main()
