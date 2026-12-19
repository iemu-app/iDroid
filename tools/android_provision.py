# SPDX-License-Identifier: GPL-2.0-or-later
"""Provision an erased Android guest from adb, for harnesses.

The current product has no setup wizard: AOSP's Provision is HOME until user 0
first unlocks, a few seconds after `sys.boot_completed`, and then sets
`device_provisioned` and `user_setup_complete` to 1 and disables its own HOME
activity, with no UI, so HOME resolves to the launcher. On such a guest
`provision` waits for that (`await_image_provisioning`) and changes nothing.

A release that carries LineageOS Setup Wizard starts a fresh guest in it: until
a person completes it, both settings stay 0, HOME resolves to the wizard, and
the status bar and quick settings stay restricted. A harness that erases such a
guest and then measures it (cold launches that press HOME, idle memory, CTS
runs) would measure the wizard instead, so it calls `provision` once the guest
has reached `sys.boot_completed`. A harness that measures the wizard itself
does not call it. The helper tells the two images apart by the package list.

On a guest with the wizard, `provision` leaves the guest provisioned the way the
wizard's last step does: both settings are 1, and HOME resolves to the launcher.
The wizard disables its own HOME activity and flow manager when it finishes,
which the shell may not do to another package's components, so the helper
disables the wizard package for user 0 instead. It changes nothing in the
image, and it changes nothing in a guest that is already provisioned.

The wizard locks the status bar while its process runs (the bar, quick settings,
heads-up alerts, the clock and every navigation key but Back) with a disable
record that only the process's death clears, and the activity manager can start
it once more after the disabling. After disabling the package the helper
force-stops it and returns only when the wizard has no process and no record in
`dumpsys statusbar`; a package that is disabled and stopped cannot start again.

The wizard starts as HOME when the user unlocks, a few seconds after
`sys.boot_completed`. A process the activity manager attached while the package
was enabled fails with a NameNotFoundException if the package is disabled before
the process has installed its content providers. So the helper changes nothing
until user 0 is unlocked and either HOME is not the wizard or the wizard holds
its status bar record, which its application class takes first, after the
providers are installed (`await_wizard_bound`).

The current image has no trade-in mode (DeviceDiagnostics is not in the
product), so adbd is one process through a first boot. A release that still
carries DeviceDiagnostics (r15 and earlier) restarts adbd twice, a few seconds
apart, some tens of seconds after `sys.boot_completed` on an unprovisioned
guest: its boot receiver enters Android's trade-in mode, which turns USB
debugging on, and the virtual Wi-Fi that is already connected ends it at once,
which turns it off (the framework restarts adbd where stock stops it). A
provisioned guest never enters trade-in mode ("Not starting trade-in mode,
device is setup"), so provisioning at `sys.boot_completed` prevents the
restarts there; a late helper finds them under way. When the helper provisions
a guest itself it returns only after adbd has stayed the same process for a few
seconds with no trade-in mode pending, which costs those seconds and no more on
a release without DeviceDiagnostics, so the harness never starts a shell that a
restart would kill.

The helper takes a `shell` callable: it runs one command string in the guest's
shell and returns its standard output, so each harness keeps its own adb
transport (a serial, a private server, a forward).
"""

from __future__ import annotations

__import__("sys").dont_write_bytecode = True

import argparse
import re
import shlex
import shutil
import subprocess
import sys
import time
from typing import Callable

SETUP_WIZARD = "org.lineageos.setupwizard"
# AOSP's provisioner, which an image without the wizard carries: HOME until it has run.
PROVISION = "com.android.provision"
# adbd must be one process for this long, with no trade-in mode pending, before a harness starts work.
SETTLE_STABLE_SECONDS = 6
# A guest that has not settled by then is not a guest to measure: the restarts end in seconds.
SETTLE_LIMIT_SECONDS = 120
# A shell that cannot reach adbd (it is restarting) is retried for this long before it is an error.
REACH_LIMIT_SECONDS = 90
# The wizard's process is gone and its status bar disable record with it, or the guest is not usable.
WIZARD_RELEASE_LIMIT_SECONDS = 30
# The unlocked user's HOME is the wizard, and its process holds the record, within this long of boot_completed.
WIZARD_BOUND_LIMIT_SECONDS = 120
# An image without the wizard has provisioned itself within this long of boot_completed: user 0 unlocks,
# and Provision runs as HOME, in a few seconds.
IMAGE_PROVISION_LIMIT_SECONDS = 120
SETTING_VALUES = ("0", "1", "null")
WIZARD_RECORD = re.compile(r"\bpkg=" + re.escape(SETUP_WIZARD) + r"(\s|$)", re.MULTILINE)
TRADE_IN_ENTER = "Enabling trade-in mode"
TRADE_IN_STOP = "Stopping trade-in mode"
HOME_INTENT = "-a android.intent.action.MAIN -c android.intent.category.HOME"

Shell = Callable[[str], str]


class ProvisionError(RuntimeError):
    """The guest did not end up provisioned."""


def _setting(shell: Shell, namespace: str, name: str) -> str:
    return shell(f"settings get {namespace} {name}").strip()


def home_package(shell: Shell) -> str:
    """The package HOME resolves to, or an empty string when none does."""
    brief = shell(f"cmd package resolve-activity --brief {HOME_INTENT}")
    # The last line of the brief form is the component, package/class.
    lines = [line.strip() for line in brief.splitlines() if "/" in line]
    return lines[-1].split("/", 1)[0] if lines else ""


def is_provisioned(shell: Shell) -> bool:
    """Whether both settings are set and HOME is neither the setup wizard nor Provision."""
    return (
        _setting(shell, "global", "device_provisioned") == "1"
        and _setting(shell, "secure", "user_setup_complete") == "1"
        and home_package(shell) not in (SETUP_WIZARD, PROVISION)
    )


def wizard_installed(shell: Shell) -> bool | None:
    """Whether the image carries the setup wizard, None when the package list could not be read.

    The list names every package of user 0, a disabled one too; the platform's own package is
    in every list, so a list without it is a shell that failed, not an image without the wizard.
    """
    packages = {line.strip() for line in shell("cmd package list packages").splitlines()}
    if "package:android" not in packages:
        return None
    return f"package:{SETUP_WIZARD}" in packages


def _state(shell: Shell) -> str:
    """The settings and HOME, as a ProvisionError names them."""
    return (
        f"device_provisioned={_setting(shell, 'global', 'device_provisioned')!r}, "
        f"user_setup_complete={_setting(shell, 'secure', 'user_setup_complete')!r}, "
        f"HOME={home_package(shell)!r}"
    )


def adbd_pid(shell: Shell) -> str:
    """adbd's process id, or an empty string while adbd is absent or the shell cannot reach it."""
    pid = shell("pidof adbd").strip()
    return pid if pid.isdigit() else ""


def trade_in_pending(shell: Shell) -> bool:
    """Whether trade-in mode was entered and not yet stopped, by the framework's own log lines."""
    log = shell("logcat -d -b all -s TradeInModeService:I")
    return log.rfind(TRADE_IN_ENTER) > log.rfind(TRADE_IN_STOP)


def wizard_processes(shell: Shell) -> list[str] | None:
    """The wizard's process ids, empty when it is not running, None when the answer is not ids."""
    answer = shell(f"pidof {SETUP_WIZARD}").strip()
    if not answer:
        return []
    identifiers = answer.split()
    return identifiers if all(identifier.isdigit() for identifier in identifiers) else None


def wizard_status_bar_record(shell: Shell) -> bool | None:
    """Whether the wizard holds a status bar disable record, None when the dump could not be read."""
    dump = shell("dumpsys statusbar")
    if "mDisableRecords" not in dump:
        return None
    return WIZARD_RECORD.search(dump) is not None


def await_wizard_bound(
    shell: Shell,
    *,
    limit_seconds: float = WIZARD_BOUND_LIMIT_SECONDS,
    sleep: Callable[[float], None] = time.sleep,
    clock: Callable[[], float] = time.monotonic,
) -> None:
    """Return once no wizard process can be binding: HOME is not the wizard, or the wizard holds its record.

    Before user 0 is unlocked HOME is Settings' FallbackHome and the wizard may start at any moment.
    Afterwards the wizard's application class takes the status bar record first thing in onCreate, which
    runs after the process has installed its content providers; androidx.startup looks up the wizard's own
    provider there, and a package disabled before that fails the lookup and kills the process.
    """
    deadline = clock() + limit_seconds
    while True:
        state = shell("am get-started-user-state 0").strip()
        seen = f"user 0 {state or 'state unreadable'}"
        if "RUNNING_UNLOCKED" in state:
            home = home_package(shell)
            if home and home != SETUP_WIZARD:
                return
            if home:
                record = wizard_status_bar_record(shell)
                if record is True:
                    return
                seen = f"HOME {home}, status bar record {'absent' if record is False else 'unreadable'}"
            else:
                # An empty answer is a shell that failed, not a HOME that is not the wizard.
                seen = "HOME unresolved"
        if clock() >= deadline:
            raise ProvisionError(
                f"the setup wizard was not bound within {limit_seconds:g} s of the helper starting: {seen}"
            )
        sleep(0.5)


def await_image_provisioning(
    shell: Shell,
    *,
    limit_seconds: float = IMAGE_PROVISION_LIMIT_SECONDS,
    sleep: Callable[[float], None] = time.sleep,
    clock: Callable[[], float] = time.monotonic,
) -> None:
    """Return once an image without the wizard has provisioned itself.

    Provision runs as HOME when user 0 first unlocks: it sets both settings and then disables its
    own activity, so HOME is the launcher once it is done. The helper writes nothing meanwhile.
    """
    deadline = clock() + limit_seconds
    while not is_provisioned(shell):
        if clock() >= deadline:
            raise ProvisionError(
                f"the guest, which has no setup wizard, did not provision itself within {limit_seconds:g} s "
                f"of the helper starting: {_state(shell)}"
            )
        sleep(0.5)


def release_wizard(
    shell: Shell,
    *,
    limit_seconds: float = WIZARD_RELEASE_LIMIT_SECONDS,
    sleep: Callable[[float], None] = time.sleep,
    clock: Callable[[], float] = time.monotonic,
) -> None:
    """Stop the disabled wizard and return once it has no process and no status bar record."""
    deadline = clock() + limit_seconds
    shell(f"am force-stop {SETUP_WIZARD}")
    while True:
        processes = wizard_processes(shell)
        record = wizard_status_bar_record(shell)
        if processes == [] and record is False:
            return
        if clock() >= deadline:
            held = {True: "held", False: "absent", None: "unreadable"}[record]
            raise ProvisionError(
                f"the setup wizard still holds the guest {limit_seconds:g} s after it was disabled: "
                f"process {' '.join(processes) if processes else ('unreadable' if processes is None else 'none')}, "
                f"status bar record {held}"
            )
        if processes != []:
            shell(f"am force-stop {SETUP_WIZARD}")
        sleep(1)


def settle(
    shell: Shell,
    *,
    stable_seconds: float = SETTLE_STABLE_SECONDS,
    limit_seconds: float = SETTLE_LIMIT_SECONDS,
    sleep: Callable[[float], None] = time.sleep,
    clock: Callable[[], float] = time.monotonic,
) -> None:
    """Return once adbd has been one process for `stable_seconds` with no trade-in mode pending."""
    deadline = clock() + limit_seconds
    last = ""
    since = clock()
    while clock() < deadline:
        pid = adbd_pid(shell)
        now = clock()
        if not pid or pid != last or trade_in_pending(shell):
            last, since = pid, now
        elif now - since >= stable_seconds:
            return
        sleep(1)
    raise ProvisionError(
        f"adbd did not settle within {limit_seconds:g} s (last process {last or 'none'!r})"
    )


def _tolerant(shell: Shell) -> Shell:
    """A shell whose transport failures read as empty output, which the callers treat as unreachable."""

    def run(command: str) -> str:
        try:
            return shell(command)
        except (subprocess.SubprocessError, OSError):
            return ""

    return run


def _reachable(shell: Shell) -> bool:
    """Whether the guest's shell answered a settings read with a value (adbd is not restarting)."""
    return _setting(shell, "global", "device_provisioned") in SETTING_VALUES


def provision(
    shell: Shell,
    *,
    settle_adbd: bool = True,
    sleep: Callable[[float], None] = time.sleep,
    clock: Callable[[], float] = time.monotonic,
) -> bool:
    """Provision the guest; whether it changed anything.

    Run it after `sys.boot_completed`. A guest that is already provisioned is
    left alone, and so is one without the setup wizard, which is waited for
    until it has provisioned itself (`await_image_provisioning`). An
    unprovisioned guest with the wizard is first waited for until the wizard is
    bound (`await_wizard_bound`); each wait raises ProvisionError at its limit.
    Raises ProvisionError when the guest is still not provisioned
    after the commands, so a harness stops instead of measuring the wizard.
    A shell that cannot reach adbd, because it is restarting, is retried, and so
    is a package list that could not be read.
    When it provisions an unprovisioned guest it returns only after adbd has
    settled (see the module description); `settle_adbd=False` skips that wait.
    """
    shell = _tolerant(shell)
    deadline = clock() + REACH_LIMIT_SECONDS
    changed = False
    while True:
        installed, unread = None, "adbd is not up"
        if _reachable(shell):
            if is_provisioned(shell):
                break
            installed, unread = wizard_installed(shell), "its package list did not read"
        if installed is None:
            if clock() >= deadline:
                raise ProvisionError(
                    f"the guest's shell did not answer within {REACH_LIMIT_SECONDS} s ({unread})"
                )
            sleep(2)
            continue
        if not installed:
            await_image_provisioning(shell, sleep=sleep, clock=clock)
            break
        changed = True
        await_wizard_bound(shell, sleep=sleep, clock=clock)
        shell("settings put global device_provisioned 1")
        shell("settings put secure user_setup_complete 1")
        shell(f"pm disable-user --user 0 {SETUP_WIZARD}")
        if not _reachable(shell):
            # adbd restarted under the commands: ask again whether they took.
            continue
        if not is_provisioned(shell):
            raise ProvisionError(
                f"the guest is not provisioned after the commands: {_state(shell)}"
            )
        break
    if changed:
        release_wizard(shell, sleep=sleep, clock=clock)
        if settle_adbd:
            settle(shell, sleep=sleep, clock=clock)
    return changed


def adb_shell(adb: str, serial: str, *, timeout: int = 60) -> Shell:
    """A shell callable over `adb -s serial shell`."""

    def run(command: str) -> str:
        result = subprocess.run(
            [adb, "-s", serial, "shell", command],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            timeout=timeout,
            check=False,
        )
        return result.stdout.replace("\r", "")

    return run


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--serial", required=True, help="the guest's adb serial (host:port)")
    parser.add_argument("--adb", default="adb")
    parser.add_argument("--timeout", type=int, default=60, help="seconds for each adb command")
    options = parser.parse_args(argv)
    adb = shutil.which(options.adb) or options.adb
    shell = adb_shell(adb, options.serial, timeout=options.timeout)
    try:
        changed = provision(shell)
    except (ProvisionError, subprocess.SubprocessError, OSError) as error:
        print(f"android_provision.py: {error}", file=sys.stderr)
        return 1
    print("provisioned the guest" if changed else "the guest was already provisioned")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
