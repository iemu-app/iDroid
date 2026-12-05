#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""An ordinary application sees one validated Wi-Fi network whose metered state the host decides, resolves names,
reaches the network over TCP, UDP, HTTP and HTTPS, and queries WifiManager without failing; one without the
INTERNET permission is refused.

The probe applications (tests/integration/android/netshim, ``--probe-apk`` and ``--nonet-apk``) report what they
see. The runner installs both on a running guest (``--serial``), runs each, then watches the default network's
callbacks while it turns the guest's metered state on and back off, and checks each case of the run. The metered
state is the host network service's global setting ``host_network_metered`` on an image whose ``dumpsys wifi``
names the host network, and the saved network's metered override (``cmd netpolicy``) on an image with the Wi-Fi
service. With ``--baseline`` (an earlier run's ``--json``) it also compares what applications see of the network
with that run's and lists each difference. It needs network access (public DNS names, connectivitycheck.gstatic.com,
www.google.com, example.com, 8.8.8.8 and 1.1.1.1). Every wait has a deadline; the probes are uninstalled at the end
unless ``--keep``. LineageOS keeps restricted networking on, so the runner puts both probes in its allowlist
(``uids_allowed_on_restricted_networks``) for the run, as Settings' network access switch does, and restores it.

usage: run_android_netshim.py --serial HOST:PORT --probe-apk APK --nonet-apk APK [--adb ADB] [--expect-metered
       yes|no] [--baseline JSON] [--json FILE] [--keep]
"""

from __future__ import annotations

# Standalone runners must not leave source-adjacent bytecode caches.
__import__("sys").dont_write_bytecode = True

import argparse
import json
import pathlib
import re
import shlex
import subprocess
import sys
import time

PACKAGE = "org.example.andarium.netshimprobe"
NONET_PACKAGE = f"{PACKAGE}.nonet"
ACTIVITY = f"{PACKAGE}.ProbeActivity"
COMMAND_SECONDS = 120
RESULT_SECONDS = 120
WATCH_SECONDS = 24
# When the runner turns the metered state on, and back off, within the watch.
METERED_ON_AT = 6
METERED_OFF_AT = 14
# The watch's clock starts when the probe does, a little after the runner's, so a
# change the runner makes shows up to this much earlier on the probe's clock.
CLOCK_SLACK_MS = 1500
METERED_SETTING = "host_network_metered"
HOST_NETWORK_DUMP = "Host network:"
# LineageOS keeps restricted networking on: an application reaches a network only once its uid is in this list,
# as Settings' network access switch puts it.
ALLOWED_UIDS_SETTING = "uids_allowed_on_restricted_networks"
TRANSPORT_WIFI = 1
CAPABILITY_INTERNET = 12
CAPABILITY_NOT_RESTRICTED = 13
WIFI_STATE_ENABLED = 3
NAME_SERVER = "10.255.255.254"
# What the comparison with a baseline covers: what applications see of the network and of WifiManager.
COMPARED = (
    ("network", "metered"),
    ("network", "allNetworks"),
    ("network", "activeInfo"),
    ("network", "wifiInfo"),
    ("network", "capabilities", "transports"),
    ("network", "capabilities", "capabilities"),
    ("network", "capabilities", "upKbps"),
    ("network", "capabilities", "downKbps"),
    ("network", "capabilities", "signalStrength"),
    ("network", "capabilities", "ownerUid"),
    ("network", "capabilities", "transportInfoClass"),
    ("network", "capabilities", "transportWifi"),
    ("network", "linkProperties", "interfaceName"),
    ("network", "linkProperties", "dnsServers"),
    ("network", "linkProperties", "domains"),
    ("network", "linkProperties", "mtu"),
    ("network", "linkProperties", "privateDnsActive"),
    ("network", "linkProperties", "httpProxy"),
    ("network", "linkProperties", "nat64Prefix"),
    ("wifi",),
)


def adb(args: argparse.Namespace, *command: str, check: bool = True) -> str:
    done = subprocess.run([args.adb, "-s", args.serial, *command], capture_output=True, text=True,
                          timeout=COMMAND_SECONDS, stdin=subprocess.DEVNULL)
    if check and done.returncode != 0:
        raise RuntimeError(f"adb {' '.join(command)}: {done.stderr.strip() or done.stdout.strip()}")
    return done.stdout


def run_probe(args: argparse.Namespace, package: str, phase: str, seconds: int = 0) -> None:
    name = "watch.json" if phase == "watch" else "result.json"
    adb(args, "shell", "am", "force-stop", package)
    adb(args, "shell", "run-as", package, "rm", "-f", f"files/{name}", check=False)
    command = ["shell", "am", "start", "-n", f"{package}/{ACTIVITY}", "--es", "phase", phase]
    if seconds:
        command += ["--ei", "seconds", str(seconds)]
    adb(args, *command)


def wait_for(args: argparse.Namespace, package: str, name: str, seconds: int) -> dict:
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        text = adb(args, "exec-out", "run-as", package, "cat", f"files/{name}", check=False)
        if text.strip().startswith("{"):
            return json.loads(text)
        time.sleep(2)
    raise TimeoutError(f"{package} wrote no {name} within {seconds} s")


def host_network(args: argparse.Namespace) -> bool:
    """Whether the image's Wi-Fi binder is the host network service's."""
    return HOST_NETWORK_DUMP in adb(args, "shell", "dumpsys", "wifi", check=False)[:4096]


def package_uid(args: argparse.Namespace, package: str) -> str:
    listing = adb(args, "shell", "pm", "list", "packages", "-U", package)
    found = re.search(rf"^package:{re.escape(package)} uid:(\d+)$", listing, re.MULTILINE)
    if not found:
        raise RuntimeError(f"no uid for {package}: {listing.strip()!r}")
    return found.group(1)


def allow_on_restricted_networks(args: argparse.Namespace, packages: tuple[str, ...]):
    """Puts the probes' uids in the restricted networking allowlist; returns what restores the list."""
    before = adb(args, "shell", "settings", "get", "global", ALLOWED_UIDS_SETTING).strip()
    listed = [uid for uid in before.split(";") if uid and before != "null"]
    wanted = listed + [uid for uid in (package_uid(args, package) for package in packages) if uid not in listed]
    # adb's shell reads the line: the list's separator must not end the command.
    adb(args, "shell", "settings", "put", "global", ALLOWED_UIDS_SETTING, shlex.quote(";".join(wanted)))

    def restore() -> None:
        if before == "null" or not before:
            adb(args, "shell", "settings", "delete", "global", ALLOWED_UIDS_SETTING, check=False)
        else:
            adb(args, "shell", "settings", "put", "global", ALLOWED_UIDS_SETTING, shlex.quote(before), check=False)
    return restore


def metered_switch(args: argparse.Namespace, shim: bool):
    """A function that turns the guest's metered state on or off, and the state to restore."""
    if shim:
        before = adb(args, "shell", "settings", "get", "global", METERED_SETTING).strip()

        def turn(on: bool) -> None:
            adb(args, "shell", "settings", "put", "global", METERED_SETTING, "1" if on else "0")

        def restore() -> None:
            if before in ("0", "1"):
                adb(args, "shell", "settings", "put", "global", METERED_SETTING, before)
            else:
                adb(args, "shell", "settings", "delete", "global", METERED_SETTING, check=False)
        return turn, restore
    # The Wi-Fi service: the network policy's metered override of the saved network. The command exits
    # with -1 whether or not it worked; the watch shows what it did.
    def turn(on: bool) -> None:
        adb(args, "shell", "cmd", "netpolicy", "set", "metered-network", "VirtWifi", "true" if on else "undefined",
            check=False)

    def restore() -> None:
        adb(args, "shell", "cmd", "netpolicy", "set", "metered-network", "VirtWifi", "undefined", check=False)
    return turn, restore


def dig(result: dict, path: tuple[str, ...]):
    value = result
    for key in path:
        if not isinstance(value, dict):
            return None
        value = value.get(key)
    return value


def addresses(result: dict, name: str) -> list:
    return dig(result, ("dns", name, "addresses")) or []


def cases(result: dict, nonet: dict, watch: dict, expect_metered: str) -> list[tuple[str, bool, str]]:
    network = result.get("network", {})
    nc = network.get("capabilities") or {}
    lp = network.get("linkProperties") or {}
    wifi = result.get("wifi", {})
    http = result.get("http", {})
    out = [
        ("active network", bool(network.get("active")), f"{network.get('active')} {network.get('error', '')}"),
        ("validated", nc.get("validated") is True, f"capabilities {nc.get('capabilities')}"),
        ("Wi-Fi transport only", nc.get("transports") == [TRANSPORT_WIFI], f"transports {nc.get('transports')}"),
        ("internet, not restricted",
         CAPABILITY_INTERNET in (nc.get("capabilities") or []) and CAPABILITY_NOT_RESTRICTED in (nc.get("capabilities") or []),
         f"capabilities {nc.get('capabilities')}"),
        ("legacy type WIFI", dig(network, ("activeInfo", "typeName")) == "WIFI"
         and dig(network, ("activeInfo", "connected")) is True, f"{network.get('activeInfo')}"),
        ("link properties", lp.get("interfaceName") == "wlan0" and any("." in a for a in lp.get("addresses", []))
         and any(r.startswith("0.0.0.0/0") for r in lp.get("routes", [])) and NAME_SERVER in lp.get("dnsServers", []),
         f"{lp.get('interfaceName')} {lp.get('addresses')} {lp.get('routes')} dns {lp.get('dnsServers')}"),
        ("wlan0 holds the address", any("." in a for a in dig(result, ("interfaces", "wlan0")) or []),
         f"{dig(result, ('interfaces', 'wlan0'))}"),
        ("DNS of public names", all(addresses(result, name) for name in ("www.google.com", "example.com")),
         f"www.google.com {addresses(result, 'www.google.com')}, example.com {addresses(result, 'example.com')}"),
        ("DNS of localhost", bool(addresses(result, "localhost")), f"{dig(result, ('dns', 'localhost'))}"),
        ("an unknown name fails", not addresses(result, "no-such-name.invalid")
         and bool(dig(result, ("dns", "no-such-name.invalid", "error"))),
         f"{dig(result, ('dns', 'no-such-name.invalid'))}"),
        ("DnsResolver API", bool(dig(result, ("dns", "resolverApi", "answer"))),
         f"{dig(result, ('dns', 'resolverApi'))}"),
        ("HTTP", dig(http, ("http://connectivitycheck.gstatic.com/generate_204", "code")) == 204,
         f"{http.get('http://connectivitycheck.gstatic.com/generate_204')}"),
        ("HTTPS", dig(http, ("https://www.google.com/generate_204", "code")) == 204
         and dig(http, ("https://example.com/", "code")) == 200,
         f"{http.get('https://www.google.com/generate_204')} {http.get('https://example.com/')}"),
        ("UDP", all(dig(result, ("udp", server, "sameId")) for server in ("8.8.8.8", "1.1.1.1")),
         f"{result.get('udp')}"),
        ("TCP", dig(result, ("tcp", "connected")) is True, f"{result.get('tcp')}"),
        ("WifiManager answers", wifi.get("present") is True and not any(key.endswith("Error") for key in wifi),
         ", ".join(f"{key}={value}" for key, value in wifi.items() if key.endswith("Error")) or "no call failed"),
        ("Wi-Fi enabled", wifi.get("enabled") is True and wifi.get("state") == WIFI_STATE_ENABLED,
         f"enabled {wifi.get('enabled')} state {wifi.get('state')}"),
        ("connection info", isinstance(wifi.get("connectionInfo"), dict)
         and dig(wifi, ("connectionInfo", "supplicantState")) == "COMPLETED",
         f"{wifi.get('connectionInfo')}"),
        ("no INTERNET: sockets refused", nonet.get("internetPermission") is False
         and bool(dig(nonet, ("tcp", "error"))) and not dig(nonet, ("tcp", "connected"))
         and all(dig(nonet, ("udp", server, "error")) for server in ("8.8.8.8", "1.1.1.1")),
         f"tcp {nonet.get('tcp')} udp {nonet.get('udp')}"),
        ("no INTERNET: names refused", not addresses(nonet, "www.google.com") and not addresses(nonet, "example.com"),
         f"{dig(nonet, ('dns', 'www.google.com'))}"),
        ("no INTERNET: WifiManager answers", dig(nonet, ("wifi", "present")) is True
         and not any(key.endswith("Error") for key in nonet.get("wifi", {})), f"{nonet.get('wifi')}"),
    ]
    if expect_metered != "any":
        want = expect_metered == "yes"
        out.append(("metered as the host says", network.get("metered") is want and nc.get("notMetered") is not want,
                    f"isActiveNetworkMetered {network.get('metered')}, NOT_METERED {nc.get('notMetered')}"))
    events = [event for event in watch.get("events", []) if event.get("kind") == "capabilities"]
    flips = [event.get("notMetered") for event in events]
    turned_on = any(event.get("notMetered") is False for event in events
                    if METERED_ON_AT * 1000 - CLOCK_SLACK_MS <= event.get("ms", 0))
    turned_off = turned_on and flips and flips[-1] is True
    lost = [event for event in watch.get("events", []) if event.get("kind") == "lost"]
    out.append(("callback on the metered change", turned_on and bool(turned_off),
                f"{len(events)} capability callbacks, NOT_METERED {flips}, {len(lost)} lost"))
    return out


def compare(result: dict, baseline: dict) -> list[str]:
    differences = []
    for path in COMPARED:
        before, after = dig(baseline, path), dig(result, path)
        if isinstance(before, dict) and isinstance(after, dict):
            for key in sorted(set(before) | set(after)):
                if before.get(key) != after.get(key):
                    differences.append(f"{'.'.join(path + (key,))}: {before.get(key)!r} -> {after.get(key)!r}")
        elif before != after:
            differences.append(f"{'.'.join(path)}: {before!r} -> {after!r}")
    return differences


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--serial", required=True, help="a running guest (host:port)")
    parser.add_argument("--probe-apk", required=True, type=pathlib.Path)
    parser.add_argument("--nonet-apk", required=True, type=pathlib.Path)
    parser.add_argument("--adb", default="adb")
    parser.add_argument("--expect-metered", choices=("yes", "no", "any"), default="no",
                        help="the host's path is metered (expensive or constrained), or not")
    parser.add_argument("--baseline", type=pathlib.Path, help="an earlier run's --json, to compare with")
    parser.add_argument("--json", type=pathlib.Path, help="write the probes' results and the cases here")
    parser.add_argument("--keep", action="store_true", help="leave the probes installed")
    args = parser.parse_args()

    adb(args, "install", "-r", "-t", str(args.probe_apk))
    adb(args, "install", "-r", "-t", str(args.nonet_apk))
    shim = host_network(args)
    disallow = allow_on_restricted_networks(args, (PACKAGE, NONET_PACKAGE))
    try:
        # The allowlist reaches the network policy through a settings observer.
        time.sleep(2)
        run_probe(args, PACKAGE, "basic")
        result = wait_for(args, PACKAGE, "result.json", RESULT_SECONDS)
        run_probe(args, NONET_PACKAGE, "basic")
        nonet = wait_for(args, NONET_PACKAGE, "result.json", RESULT_SECONDS)
        turn, restore = metered_switch(args, shim)
        switch_error = None
        try:
            run_probe(args, PACKAGE, "watch", WATCH_SECONDS)
            started = time.monotonic()
            time.sleep(METERED_ON_AT)
            turn(True)
            time.sleep(max(0.0, METERED_OFF_AT - (time.monotonic() - started)))
            turn(False)
        except RuntimeError as problem:
            # The watch still reports what the network did; the metered case fails on its own.
            switch_error = str(problem)
        finally:
            restore()
        watch = wait_for(args, PACKAGE, "watch.json", WATCH_SECONDS + RESULT_SECONDS)
        if switch_error:
            watch["switchError"] = switch_error
    finally:
        disallow()
        for package in (PACKAGE, NONET_PACKAGE):
            adb(args, "shell", "am", "force-stop", package, check=False)
            if not args.keep:
                adb(args, "uninstall", package, check=False)
    checked = cases(result, nonet, watch, args.expect_metered)
    width = max(len(name) for name, _, _ in checked)
    print(f"image: {'host network service' if shim else 'Wi-Fi service'}")
    for name, passed, detail in checked:
        print(f"{'PASS' if passed else 'FAIL'}  {name:<{width}}  {detail}")
    differences = []
    if args.baseline:
        differences = compare(result, json.loads(args.baseline.read_text())["result"])
        print(f"{len(differences)} differences from {args.baseline.name}")
        for line in differences:
            print(f"  {line}")
    if args.json:
        args.json.write_text(json.dumps({
            "hostNetwork": shim, "result": result, "nonet": nonet, "watch": watch,
            "cases": [{"case": name, "passed": passed, "detail": detail} for name, passed, detail in checked],
            "differences": differences}, indent=1))
    return 0 if all(passed for _, passed, _ in checked) else 1


if __name__ == "__main__":
    sys.exit(main())
