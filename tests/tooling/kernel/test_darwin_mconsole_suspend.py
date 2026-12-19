#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Exercise the management console's wake bookkeeping without booting a guest.

A host suspend that queued behind another console request must not put the
guest to sleep after the host's wake. The count of wakes, the stamp a queued
request takes in the interrupt, and the two tests on them are cut out of each
checked-out kernel submodule's driver and compiled, in C, against the small
kernel stand-in in mconsole-suspend/; driver.cpp plays the console around
them. The handlers that call them are not compiled, so this test also checks
in the source that
the interrupt stamps before it queues, that the suspend claims
suspend_request before it asks whether a wake overtook it and before it
enters the PM core, and that the wake records itself through the helper.
"""

__import__("sys").dont_write_bytecode = True

from pathlib import Path
import subprocess
import tempfile

import kernel_checkouts

FILE = "arch/um/drivers/mconsole_kern.c"
FIRST = "static struct mc_request *suspend_request;"
HELPER = "static bool mconsole_overtaken("

TAIL = """
void test_note_wake(void)
{
	mconsole_note_wake();
}

bool test_overtaken(const struct mc_request *request)
{
	return mconsole_overtaken(request);
}

struct mc_request **test_suspend_request(void)
{
	return &suspend_request;
}

bool *test_suspend_woken(void)
{
	return &suspend_woken;
}

/* The suspend's own task, which only the handlers read. */
struct task_struct **test_suspend_requester(void)
{
	return &suspend_requester;
}
"""


def run(*args, cwd=None):
    subprocess.run(args, cwd=cwd, check=True, timeout=60)


def before(lines, first, second):
    """Whether the first line is present and comes before the second."""
    firsts = [i for i, text in enumerate(lines) if first in text]
    seconds = [i for i, text in enumerate(lines) if second in text]
    return bool(firsts) and bool(seconds) and firsts[0] < seconds[0]


def call_order(lines):
    if not before(
        lines, "mconsole_stamp_request(&new->request);", "list_add(&new->list, &mc_requests);"
    ):
        raise SystemExit("the interrupt must stamp a request before it queues it")
    if not before(lines, "cmpxchg(&suspend_request, NULL, req)", "mconsole_overtaken(req)"):
        raise SystemExit("a suspend must claim suspend_request before it reads the wakes")
    if not before(lines, "mconsole_overtaken(req)", "error = pm_suspend(PM_SUSPEND_MEM);"):
        raise SystemExit("a suspend must ask whether a wake overtook it before the PM core")
    if not before(lines, "mconsole_note_wake();", "pm_system_wakeup();"):
        raise SystemExit("a wake must record itself before it wakes the PM core")


def main():
    fixtures = Path(__file__).with_name("mconsole-suspend")
    for checkout in kernel_checkouts.checkouts():
        lines = kernel_checkouts.lines(checkout, FILE)
        call_order(lines)
        # From suspend_request to the end of mconsole_overtaken().
        text = kernel_checkouts.functions(lines, FIRST, HELPER)
        with tempfile.TemporaryDirectory(prefix="uml-mconsole-suspend-") as temporary:
            work = Path(temporary)
            source = work / "mconsole_suspend.c"
            source.write_text('#include "kernel.h"\n' + text + TAIL, encoding="utf-8")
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
                str(work / "mconsole_suspend.o"),
            )
            run(
                "c++",
                "-std=c++20",
                "-Wall",
                "-Wextra",
                "-Werror",
                f"-I{fixtures}",
                str(fixtures / "driver.cpp"),
                str(work / "mconsole_suspend.o"),
                "-o",
                str(work / "check"),
            )
            run(str(work / "check"))


if __name__ == "__main__":
    main()
