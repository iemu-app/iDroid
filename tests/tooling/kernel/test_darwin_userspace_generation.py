#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Exercise the Darwin port's user-mode return loop each kernel ships.

The loop (userspace() in arch/um/os-Darwin/skas/process.c) is built from each
checked-out kernel submodule, so every commit that changes it is tested too.
The host keeps one active address-space generation per carrier thread, and the
guest entry and the fault retry depend on it being the task's own. The driver
runs the loop as one task whose every sleeping or migrating kernel call lets
another process's task run on the thread, and checks that no guest entry and no
fault retry finds another process's generation active, and that a failed
activation ends the task before the entry's PSTATE.SS or dispatch flags are set.

A loop that reads the task's mm once, before its loop, instead of for every entry
passes every scenario but the one where an exec installs another mm, so the test
also runs that mutation of the loop and requires it to fail.

A line's loop is run. A slice's loop needs its x86 sysdep headers, which the
fixture does not stand in for, so only the order of its calls is checked.
"""

__import__("sys").dont_write_bytecode = True

from pathlib import Path
import platform
import re
import subprocess
import sys
import tempfile

import kernel_checkouts

# The sources and the port's own headers they include. Several commits change them.
FILES = (
    "arch/um/os-Darwin/skas/process.c",
    "arch/um/os-Darwin/bridge.h",
    "arch/um/os-Darwin/internal.h",
    "arch/um/os-Darwin/uml_darwin_abi.h",
    "arch/um/os-Darwin/uml_darwin_abi_identity.h",
    "arch/um/os-Darwin/uml_darwin_bridge.h",
    "arch/um/os-Darwin/uml_darwin_cpu.h",
    "arch/um/os-Darwin/uml_darwin_host.h",
    "arch/um/os-Darwin/uml_darwin_memory.h",
    "arch/um/os-Darwin/uml_darwin_network.h",
    "arch/um/os-Darwin/uml_darwin_files.h",
    "arch/um/include/shared/darwin-address-space.h",
    "arch/arm64/um/shared/sysdep/archsetjmp.h",
    "arch/arm64/um/shared/sysdep/faultinfo.h",
    "arch/arm64/um/shared/sysdep/ptrace.h",
    "arch/arm64/um/shared/sysdep/sme.h",
)
# Upstream headers the sources include and the fixture's os.h stands in for.
UPSTREAM_HEADERS = (
    "as-layout.h",
    "kern_util.h",
    "longjmp.h",
    "skas.h",
    "smp.h",
)


def run(*args, cwd=None, timeout=120):
    subprocess.run(args, cwd=cwd, check=True, timeout=timeout)


def is_slice(checkout):
    """Whether the submodule is a slice's: its source.env names one."""
    identity = kernel_checkouts.kernel_source.load(checkout.parent / "source.env")
    return identity.line is not None


def check_call_order(source, label):
    """The loop activates once the interrupt registration is checked, before it
    prepares the entry, and every fault retry goes through the helper that does."""
    start = source.index("void userspace(")
    loop = source[start:]
    order = (
        'fatal_userspace(registers, "interrupt registration"',
        "activate_generation(registers, mm_id);",
        "begin_guest_step(registers)",
        "darwin_ipi_guest_begin();",
        "darwin_uml_enter_guest(",
    )
    positions = [loop.find(call) for call in order]
    if -1 in positions or positions != sorted(positions):
        sys.exit(
            f"{label}: the loop does not activate between the interrupt registration and the entry's "
            f"preparation: {positions}"
        )
    retries = re.findall(r"darwin_uml_vm_retry_fault\(\s*[^)\s]", source)
    if len(retries) != 1 or source.count("activate_generation(registers, mm_id);") != 2:
        sys.exit(f"{label}: a fault retry bypasses retry_guest_fault()")


def run_loop(checkout, fixtures, label):
    """Build the checkout's loop with the fixture, run it, and run the mutation."""
    with tempfile.TemporaryDirectory(prefix="uml-userspace-generation-") as temporary:
        work = Path(temporary)
        kernel_checkouts.copy(checkout, work, FILES)
        include = work / "include"
        for name in UPSTREAM_HEADERS:
            (include / name).parent.mkdir(parents=True, exist_ok=True)
            (include / name).write_text("#include <os.h>\n")
        search = [
            f"-I{fixtures}",
            f"-I{include}",
            f"-I{work}/arch/um/os-Darwin",
            f"-I{work}/arch/um/include/shared",
            f"-I{work}/arch/arm64/um/shared",
        ]
        source = work / "arch/um/os-Darwin/skas/process.c"

        def build(path, name):
            process = work / f"{name}.o"
            run(
                "cc",
                "-std=gnu11",
                "-Wall",
                "-Werror",
                "-D_GNU_SOURCE",
                "-DUML_HOST_DARWIN",
                *search,
                "-c",
                str(path),
                "-o",
                str(process),
            )
            run(
                "c++",
                "-std=c++20",
                "-Wall",
                "-Wextra",
                "-Werror",
                "-DUML_HOST_DARWIN",
                *search,
                str(fixtures / "driver.cpp"),
                str(process),
                "-o",
                str(work / name),
            )
            return work / name

        run(str(build(source, "check")))
        # The same loop with the task's mm read once, before the loop.
        text = source.read_text()
        per_entry = "\tfor (;;) {\n\t\tstruct mm_id *mm_id = current_mm_id();\n"
        if text.count(per_entry) != 1:
            sys.exit(f"{label}: the loop no longer reads the task's mm at the top of each entry")
        cached = source.with_name("process_cached_mm.c")
        cached.write_text(
            text.replace(per_entry, "\tstruct mm_id *mm_id = current_mm_id();\n\tfor (;;) {\n")
        )
        if (
            subprocess.run(
                [str(build(cached, "check_cached_mm"))], stdout=subprocess.DEVNULL, timeout=120
            ).returncode
            == 0
        ):
            sys.exit(f"{label}: a loop that caches the task's mm passes the test")
        check_call_order(text, label)


def main():
    if platform.system() != "Darwin":
        print("Darwin user-mode return loop regression is only applicable on macOS")
        return
    fixtures = Path(__file__).with_name("userspace-generation")
    for checkout in kernel_checkouts.checkouts():
        label = str(checkout)
        if is_slice(checkout):
            check_call_order((checkout / "arch/um/os-Darwin/skas/process.c").read_text(), label)
        else:
            run_loop(checkout, fixtures, label)


if __name__ == "__main__":
    main()
