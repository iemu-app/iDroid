#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Boot console_printer_init.cpp on the Android kernel with a console reader
that falls behind, and check what reaches the host.

The Android product runs a user build, whose image gives no shell that may
panic the kernel. This runner builds the freestanding console_printer_init.cpp
as the guest's /init, puts it in a kernelless v4 boot image in the init_boot
partition of an APFS clone of the release's system disk (as
tests/integration/darwinfs/run_darwinfs.py does), and reads the emulator's
console until the guest logs "cprobe: ready". It then stops reading for
--hold seconds while the guest floods the kernel log with numbered lines,
more than the console's host pipe holds, and panics the kernel through
/proc/sysrq-trigger. It requires every flood line, in order, the guest's own
timing line, and the panic's text on the console, and no write to /dev/kmsg
slower than --slowest-ms: the kernel's console printer thread waits for the
reader, so neither a line nor the panic is lost, and no printk() caller
waits for it.

    tests/integration/kernel/run_guest_console_printer.py --emulator BIN \\
        --release RELEASE --work DIR --cxx CLANG++
"""
from __future__ import annotations

__import__("sys").dont_write_bytecode = True

import argparse
import os
import re
import subprocess
import sys
import threading
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "darwinfs"))

from run_darwinfs import boot_image, cpio, make_release  # noqa: E402

TIMEOUT_SECONDS = 300
FLOOD_LINES = 900
PANIC = "Kernel panic - not syncing: sysrq triggered crash"


def build_init(cxx: str, work: Path) -> bytes:
    out = work / "init"
    subprocess.run([cxx, "--target=aarch64-unknown-linux-gnu", "-std=c++20",
                    "-O2", "-Wall", "-Wextra", "-Werror", "-march=armv8-a",
                    "-ffreestanding", "-fno-exceptions", "-fno-rtti",
                    "-fno-stack-protector", "-fno-asynchronous-unwind-tables",
                    "-nostdlib", "-static", "-fuse-ld=lld", "-Wl,-e,_start",
                    "-Wl,-s", str(HERE / "console_printer_init.cpp"), "-o",
                    str(out)], check=True, timeout=120, stdin=subprocess.DEVNULL)
    return out.read_bytes()


def read_console(stream, output: bytearray, hold: float,
                 held: list[float]) -> None:
    """Read the console to its end, stopping for `hold` seconds once the
    guest says it is ready."""
    descriptor = stream.fileno()
    paused = False
    while True:
        chunk = os.read(descriptor, 65536)
        if not chunk:
            return
        output.extend(chunk)
        if not paused and b"cprobe: ready" in output:
            paused = True
            start = time.monotonic()
            time.sleep(hold)
            held.append(time.monotonic() - start)


def check(console: str, slowest_ms: float) -> int:
    failures = []
    indices = [int(match) for match in
               re.findall(r"cprobe: line (\d{4}) ", console)]
    missing = sorted(set(range(FLOOD_LINES)) - set(indices))
    if missing:
        failures.append(f"{len(missing)} flood lines missing, the first "
                        f"{missing[:5]}")
    if any(later < earlier for earlier, later in zip(indices, indices[1:])):
        failures.append("flood lines out of order")
    timing = re.search(r"cprobe: flood lines=(\d+) slowest_write_us=(\d+) "
                       r"total_us=(\d+)", console)
    if timing is None:
        failures.append("no timing line")
    else:
        slowest = int(timing.group(2)) / 1000
        print(f"guest: {timing.group(1)} lines in "
              f"{int(timing.group(3)) / 1000:.1f} ms, slowest write "
              f"{slowest:.2f} ms")
        if slowest > slowest_ms:
            failures.append(f"a /dev/kmsg write took {slowest:.1f} ms")
    panic = console.find(PANIC)
    if panic < 0:
        failures.append("no panic text")
    elif indices and panic < console.rfind("cprobe: line"):
        failures.append("panic text before the last flood line")
    if "Call trace" not in console[max(panic, 0):] and \
            "Call Trace" not in console[max(panic, 0):]:
        failures.append("no call trace after the panic text")
    for failure in failures:
        print(f"[FAIL] {failure}")
    if not failures:
        print(f"[PASS] {len(set(indices))} flood lines in order, the timing "
              f"line and the panic with its trace")
    return len(failures)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--emulator", type=Path, required=True,
                        help="the macos-android17 uml-darwin-android17")
    parser.add_argument("--release", type=Path, required=True,
                        help="an installed Android release")
    parser.add_argument("--work", type=Path, required=True,
                        help="scratch directory for the test release and the instance's folders")
    parser.add_argument("--cxx", default="clang++",
                        help="a clang++ that targets aarch64 Linux with lld")
    parser.add_argument("--hold", type=float, default=5,
                        help="seconds the console stays unread (default 5)")
    parser.add_argument("--slowest-ms", type=float, default=100,
                        help="the slowest /dev/kmsg write allowed "
                        "(default 100)")
    parser.add_argument("--console", type=Path,
                        help="also save the console output here")
    options = parser.parse_args()

    work = options.work.resolve()
    work.mkdir(parents=True, exist_ok=True)
    ramdisk = cpio([("dev", 0o040755, b""), ("proc", 0o040755, b""),
                    ("init", 0o100755, build_init(options.cxx, work))])
    release = work / "release"
    make_release(options.release.resolve(), release, boot_image(ramdisk))
    command = [str(options.emulator), f"--android-release={release}",
               f"--android-data-folder={work / 'data'}",
               f"--android-metadata-folder={work / 'metadata'}",
               "ncpus=2", "mem=1G"]
    output = bytearray()
    held: list[float] = []
    with open(work / "stderr.log", "wb") as errors:
        guest = subprocess.Popen(command, stdin=subprocess.DEVNULL,
                                 stdout=subprocess.PIPE, stderr=errors)
        reader = threading.Thread(target=read_console,
                                  args=(guest.stdout, output, options.hold,
                                        held), daemon=True)
        reader.start()
        try:
            guest.wait(timeout=TIMEOUT_SECONDS)
        except subprocess.TimeoutExpired:
            guest.kill()
            guest.wait(timeout=30)
            print(f"[FAIL] the guest did not end in {TIMEOUT_SECONDS} s")
        reader.join(timeout=30)
    console = output.decode(errors="replace")
    if options.console:
        options.console.write_text(console)
    if not held:
        print("\n".join(console.splitlines()[-30:]))
        print("[FAIL] the guest never said it was ready")
        return 1
    print(f"console unread for {held[0]:.1f} s; emulator status "
          f"{guest.returncode}")
    return 1 if check(console, options.slowest_ms) else 0


if __name__ == "__main__":
    sys.exit(main())
