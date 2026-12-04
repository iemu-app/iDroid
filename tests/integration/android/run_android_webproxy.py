#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""An Android application whose WebView client answers requests itself (shouldInterceptRequest) sees every request
of its pages, sub-resources of ordinary sites included, when Android's WebView is the device's web view.

The probe application (tests/integration/android/webproxy, ``--probe-apk``) serves https://probe.idroid.test/ and its
parts from its client, refuses a blocked host's script, leaves the rest to the network, and then loads a public page
that sets a cookie. The runner installs it on a running guest of the iOS application (``--serial``; the guest's
WebView provider must be one that answers the device's proxy, host services capability ``webview.proxy``), waits for
its result and checks each case of CASES. It needs network access (www.example.com, httpbin.org and a public
WebSocket echo server). Every wait has a deadline; the probe is uninstalled at the end unless ``--keep``.

usage: run_android_webproxy.py --serial HOST:PORT --probe-apk APK [--adb ADB] [--seconds N] [--keep] [--json FILE]
"""

from __future__ import annotations

# Standalone runners must not leave source-adjacent bytecode caches.
__import__("sys").dont_write_bytecode = True

import argparse
import json
import pathlib
import subprocess
import sys
import time

PACKAGE = "org.example.andarium.webproxyprobe"
COMPONENT = f"{PACKAGE}/.ProbeActivity"
PAGE = "https://probe.idroid.test/"
COOKIE_PAGE = "https://httpbin.org/cookies/set?webproxy=1"
COMMAND_SECONDS = 120
# The probe's page runs `seconds`, then the cookie page loads; the rest is the network's.
RESULT_GRACE_SECONDS = 60
SUBRESOURCES = [
    "https://cdn.idroid.test/style.css",
    "https://probe.idroid.test/app.js",
    "https://blocked.idroid.test/ad.js",
    "https://probe.idroid.test/api",
    "https://www.example.com/?probe=",
]


def adb(args: argparse.Namespace, *command: str, check: bool = True) -> str:
    done = subprocess.run([args.adb, "-s", args.serial, *command], capture_output=True, text=True,
                          timeout=COMMAND_SECONDS, stdin=subprocess.DEVNULL)
    if check and done.returncode != 0:
        raise RuntimeError(f"adb {' '.join(command)}: {done.stderr.strip() or done.stdout.strip()}")
    return done.stdout


def wait_for_result(args: argparse.Namespace) -> dict:
    deadline = time.monotonic() + args.seconds + RESULT_GRACE_SECONDS
    while time.monotonic() < deadline:
        text = adb(args, "exec-out", "run-as", PACKAGE, "cat", "files/result.json", check=False)
        if text.strip().startswith("{"):
            return json.loads(text)
        time.sleep(2)
    raise TimeoutError("the probe wrote no result")


def cases(result: dict) -> list[tuple[str, bool, str]]:
    page = result.get("page", {})
    seen = result.get("seen", [])
    loaded = result.get("loaded", [])
    asked = {entry["url"]: entry for entry in seen}

    def asked_as(url: str, main: bool) -> bool:
        # A URL ending in "=" stands for any value of its last query field.
        found = [entry for name, entry in asked.items() if name == url or (url.endswith("=") and name.startswith(url))]
        return any(entry.get("main") is main for entry in found)

    out = [
        ("main frame asked", asked_as(PAGE, True), f"{PAGE} main={asked.get(PAGE, {}).get('main')}"),
        ("sub-resources asked", all(asked_as(url, False) for url in SUBRESOURCES),
         ", ".join(url for url in SUBRESOURCES if not asked_as(url, False)) or "all five, not main frame"),
        ("substituted response", page.get("substituted") == "yes" and page.get("color") == "rgb(1, 2, 3)"
         and page.get("fetch") == 42,
         f"script={page.get('substituted')} css={page.get('color')} fetch={page.get('fetch')}"),
        ("blocked request", page.get("blockedError") is True and not page.get("blockedLoaded"),
         f"error={page.get('blockedError')} loaded={page.get('blockedLoaded')}"),
        ("secure context", page.get("secure") is True and page.get("subtle") is True and page.get("digest") is True,
         f"isSecureContext={page.get('secure')} subtle={page.get('subtle')} digest={page.get('digest')}"),
        ("cookies", "page=1" in page.get("cookie", "") and "page=1" in result.get("pageCookies", "")
         and "webproxy" in result.get("cookieBody", "") and "webproxy=1" in result.get("networkCookies", ""),
         f"page={page.get('cookie')!r} manager={result.get('pageCookies')!r} "
         f"network={result.get('networkCookies')!r}"),
        ("no Cookie header to the client", not any(entry.get("cookie") for entry in seen),
         f"{sum(1 for entry in seen if entry.get('cookie'))} of {len(seen)} with Cookie"),
        ("WebSocket", page.get("webSocket") == "webproxy", f"echo={page.get('webSocket')!r}"),
        ("onLoadResource", all(url in loaded for url in SUBRESOURCES[:4]), f"{len(loaded)} loads reported"),
        ("network main frame asked", asked_as(COOKIE_PAGE, True), COOKIE_PAGE),
        # The proxy's own leaf names the host as its own issuer; a server's certificate names its CA.
        ("certificate of the server", bool(result.get("certificateTo")) and bool(result.get("certificateBy"))
         and result.get("certificateBy") != result.get("certificateTo"),
         f"to={result.get('certificateTo')} by={result.get('certificateBy')}"),
    ]
    return out


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--serial", required=True, help="a running guest of the iOS application (host:port)")
    parser.add_argument("--probe-apk", required=True, type=pathlib.Path)
    parser.add_argument("--adb", default="adb")
    parser.add_argument("--seconds", type=int, default=6, help="how long the probe's page runs before it reports")
    parser.add_argument("--keep", action="store_true", help="leave the probe installed")
    parser.add_argument("--json", type=pathlib.Path, help="also write the probe's result and the cases here")
    args = parser.parse_args()

    adb(args, "install", "-r", "-t", str(args.probe_apk))
    try:
        adb(args, "shell", "am", "force-stop", PACKAGE)
        adb(args, "shell", "am", "start", "-W", "-n", COMPONENT, "--ei", "seconds", str(args.seconds))
        result = wait_for_result(args)
    finally:
        adb(args, "shell", "am", "force-stop", PACKAGE, check=False)
        if not args.keep:
            adb(args, "uninstall", PACKAGE, check=False)
    checked = cases(result)
    width = max(len(name) for name, _, _ in checked)
    for name, passed, detail in checked:
        print(f"{'PASS' if passed else 'FAIL'}  {name:<{width}}  {detail}")
    if args.json:
        args.json.write_text(json.dumps({"result": result, "cases": [
            {"case": name, "passed": passed, "detail": detail} for name, passed, detail in checked]}, indent=1))
    return 0 if all(passed for _, passed, _ in checked) else 1


if __name__ == "__main__":
    sys.exit(main())
