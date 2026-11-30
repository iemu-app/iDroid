#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Exercise the Darwin kernel's host workers without booting a guest.

The workers (os-Darwin/host_call.c) are built as the series leave them, with
the host-call declarations the series add to os.h in front, and driver.cpp
plays the kernel: it queues calls, raises nothing itself, and checks the order
calls start in, the hand-over of a call whose caller spins, the completion list
and vector, the drain a suspend waits on, and the stop at the run's end.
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

SOURCE = "arch/um/os-Darwin/host_call.c"
DECLARATIONS_FIRST = " * host_call.c: a host call that a host worker makes"
DECLARATIONS_LAST = "long os_host_file_call_run(struct os_host_call *call);"
LINES = (
    ROOT / "kernel/mainline-6.18/patches/metadata.env",
    ROOT / "kernel/mainline-6.18/slices/x86_64/patches/metadata.env",
)


def run(*args, cwd=None):
    subprocess.run(args, cwd=cwd, check=True, timeout=60)


def materialize(work, line):
    """Write host_call.c as the line's series leave it, and return the
    host-call declarations its topic adds to os.h."""
    declarations = None
    for series in kernel_series.check(kernel_series.load_line(line)):
        for patch in series.patches:
            text = patch.read_text(encoding="utf-8")
            if SOURCE in text:
                run("git", "apply", f"--include={SOURCE}", str(patch), cwd=work)
            added = [row[1:] for row in text.splitlines()
                     if row.startswith("+") and not row.startswith("+++")]
            first = next((i for i, row in enumerate(added)
                          if row.startswith(DECLARATIONS_FIRST)), None)
            if declarations is None and first is not None:
                start = first - 1
                end = added.index(DECLARATIONS_LAST)
                declarations = "\n".join(added[start:end + 1]) + "\n"
    if declarations is None or not (work / SOURCE).is_file():
        raise SystemExit(f"no topic of {line} adds the host workers")
    return declarations


def main():
    if platform.system() != "Darwin":
        print("the host workers are Darwin code; nothing to check here")
        return
    fixtures = Path(__file__).with_name("host-calls")
    for line in LINES:
        with tempfile.TemporaryDirectory(prefix="uml-host-calls-") as temporary:
            work = Path(temporary)
            declarations = materialize(work, line)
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
