#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Android's captures show what the host draws in and over the guest's display, and nothing asks while none runs.

On a running guest whose host draws Home and WebViews in display-layer regions (Andarium on iOS or in the iOS
Simulator, with route p0022's capture topic in the image), the runner checks:

- ``home``: a screenshot of the native Home (``screencap``) is not black where Home lies; with ``--host-screenshot``
  it is also, cell by cell, the picture the host shows;
- ``webview``: with the WebView probe (``--probe-apk``) holding its page of four colours, a screenshot shows the four
  colours where the page lies;
- ``mirror``: a screen recording (``screenrecord`` to raw frames, a mirroring virtual display) shows them too;
- ``idle``: while nothing captures, SurfaceFlinger asks the host for nothing (no ``HostCapture`` line of a capture or
  a mirror in the log).

``--before`` runs the same captures on a guest without the topic and only reports what they show (the black areas),
keeping the images with ``--keep DIR``. It prints one line per check and fails when a check fails.

usage: run_android_capture.py --serial HOST:PORT [--probe-apk APK] [--host-screenshot COMMAND] [--keep DIR]
                              [--idle-seconds N] [--before]
"""

from __future__ import annotations

# Standalone runners must not leave source-adjacent bytecode caches.
__import__("sys").dont_write_bytecode = True

import argparse
import pathlib
import shlex
import struct
import subprocess
import sys
import tempfile
import time

PROBE = "org.example.andarium.webviewprobe"
PROBE_ACTIVITY = f"{PROBE}/.ProbeActivity"
COMMAND_SECONDS = 120
SETTLE_SECONDS = 4
# The four colours of the probe's page, from the top left in reading order.
QUADRANTS = ((255, 0, 0), (0, 255, 0), (0, 0, 255), (255, 255, 0))
COLOUR_TOLERANCE = 60


class Failure(Exception):
    """A step of the run that did not work."""


class Guest:
    def __init__(self, adb: str, serial: str) -> None:
        self.adb, self.serial = adb, serial

    def run(self, *arguments: str, check: bool = True, timeout: int = COMMAND_SECONDS) -> bytes:
        try:
            done = subprocess.run([self.adb, "-s", self.serial, *arguments], stdin=subprocess.DEVNULL,
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=timeout)
        except subprocess.TimeoutExpired:
            raise Failure(f"adb {' '.join(arguments)} took more than {timeout} s") from None
        if check and done.returncode != 0:
            raise Failure(f"adb {' '.join(arguments)} failed ({done.returncode}): "
                          f"{done.stderr.decode(errors='replace').strip()}")
        return done.stdout

    def shell(self, command: str, check: bool = True, timeout: int = COMMAND_SECONDS) -> str:
        return self.run("shell", command, check=check, timeout=timeout).decode(errors="replace")


class Picture:
    """An RGB(A) picture as rows of bytes."""

    def __init__(self, width: int, height: int, channels: int, pixels: bytes) -> None:
        self.width, self.height, self.channels, self.pixels = width, height, channels, pixels

    def at(self, x: int, y: int) -> tuple[int, int, int]:
        offset = (y * self.width + x) * self.channels
        return self.pixels[offset], self.pixels[offset + 1], self.pixels[offset + 2]

    def mean(self, left: float, top: float, right: float, bottom: float) -> tuple[float, float, float]:
        """The mean colour of a part of the picture given in fractions of its size, sampled on a grid."""
        sums = [0.0, 0.0, 0.0]
        count = 0
        for row in range(12):
            y = int((top + (bottom - top) * (row + 0.5) / 12) * self.height)
            for column in range(12):
                x = int((left + (right - left) * (column + 0.5) / 12) * self.width)
                for channel, value in enumerate(self.at(min(x, self.width - 1), min(y, self.height - 1))):
                    sums[channel] += value
                count += 1
        return sums[0] / count, sums[1] / count, sums[2] / count

    def lit(self, left: float, top: float, right: float, bottom: float) -> float:
        """The share of sampled pixels in a part of the picture that are not black."""
        lit = total = 0
        for row in range(40):
            y = min(int((top + (bottom - top) * (row + 0.5) / 40) * self.height), self.height - 1)
            for column in range(40):
                x = min(int((left + (right - left) * (column + 0.5) / 40) * self.width), self.width - 1)
                lit += max(self.at(x, y)) > 24
                total += 1
        return lit / total


def screencap(guest: Guest) -> Picture:
    """The guest's screenshot from ``screencap``'s raw form: a header of 3 or 4 words, then RGBA."""
    data = guest.run("exec-out", "screencap")
    if len(data) < 12:
        raise Failure("screencap returned nothing")
    width, height, _format = struct.unpack_from("<III", data)
    header = len(data) - width * height * 4
    if header not in (12, 16):
        raise Failure(f"screencap returned {len(data)} bytes for {width}x{height}")
    return Picture(width, height, 4, data[header:])


def save_ppm(picture: Picture, path: pathlib.Path) -> None:
    rgb = bytearray()
    for offset in range(0, len(picture.pixels), picture.channels):
        rgb += picture.pixels[offset:offset + 3]
    path.write_bytes(f"P6 {picture.width} {picture.height} 255\n".encode() + bytes(rgb))


def read_bmp(path: pathlib.Path) -> Picture:
    """A 24- or 32-bit uncompressed BMP, as the Simulator's screenshot writes one."""
    data = path.read_bytes()
    if data[:2] != b"BM":
        raise Failure(f"{path} is not a BMP")
    offset, = struct.unpack_from("<I", data, 10)
    width, height, _planes, bits = struct.unpack_from("<iiHH", data, 18)
    channels = bits // 8
    if channels not in (3, 4):
        raise Failure(f"{path} has {bits} bits a pixel")
    stride = (width * channels + 3) & ~3
    rows = range(abs(height) - 1, -1, -1) if height > 0 else range(abs(height))
    pixels = bytearray()
    for row in rows:
        line = data[offset + row * stride: offset + row * stride + width * channels]
        for x in range(0, len(line), channels):
            pixels += bytes((line[x + 2], line[x + 1], line[x]))
    return Picture(width, abs(height), 3, bytes(pixels))


def near(colour: tuple[float, float, float], wanted: tuple[int, int, int]) -> bool:
    return all(abs(value - target) <= COLOUR_TOLERANCE for value, target in zip(colour, wanted))


def quadrant_colours(picture: Picture, top: float, bottom: float) -> list[tuple[float, float, float]]:
    """The mean colour of each quarter of the page, which lies between `top` and `bottom` (fractions)."""
    middle = (top + bottom) / 2
    margin = 0.08
    return [picture.mean(0.0 + margin, top + margin, 0.5 - margin, middle - margin),
            picture.mean(0.5 + margin, top + margin, 1.0 - margin, middle - margin),
            picture.mean(0.0 + margin, middle + margin, 0.5 - margin, bottom - margin),
            picture.mean(0.5 + margin, middle + margin, 1.0 - margin, bottom - margin)]


def report(name: str, ok: bool, detail: str, results: dict[str, bool]) -> None:
    results[name] = ok
    print(f"check {name} {'pass' if ok else 'fail'} {detail}", flush=True)


def check_home(guest: Guest, options: argparse.Namespace, results: dict[str, bool]) -> None:
    guest.shell("input keyevent KEYCODE_HOME")
    time.sleep(SETTLE_SECONDS)
    picture = screencap(guest)
    if options.keep:
        save_ppm(picture, options.keep / "home.ppm")
    lit = picture.lit(0.05, 0.15, 0.95, 0.85)
    detail = f"{picture.width}x{picture.height}, {lit:.0%} of Home's area lit"
    if options.host_screenshot:
        with tempfile.TemporaryDirectory() as directory:
            path = pathlib.Path(directory) / "host.bmp"
            command = [part.replace("{path}", str(path)) for part in shlex.split(options.host_screenshot)]
            subprocess.run(command, check=True, stdin=subprocess.DEVNULL, timeout=COMMAND_SECONDS,
                           stdout=subprocess.DEVNULL)
            host = read_bmp(path)
        cells = matching = 0
        for row in range(3, 13):
            for column in range(6):
                area = (column / 6, row / 16, (column + 1) / 6, (row + 1) / 16)
                cells += 1
                guest_mean = picture.mean(*area)
                host_mean = host.mean(*area)
                matching += all(abs(a - b) <= 48 for a, b in zip(guest_mean, host_mean))
        detail += f", {matching}/{cells} cells match the host's screenshot"
        report("home", lit >= 0.10 and matching >= cells * 0.7, detail, results)
    else:
        report("home", lit >= 0.10, detail, results)


# Where the probe's page lies, top and bottom as fractions of the screen: it fills the activity, between the status
# bar and the navigation bar, which take less than a tenth of the screen each.
PAGE = (0.08, 0.92)


def check_webview(guest: Guest, options: argparse.Namespace, results: dict[str, bool]) -> None:
    guest.run("install", "-r", "-g", str(options.probe_apk), timeout=300)
    guest.shell(f"am force-stop {PROBE}")
    guest.shell(f"am start -W -n {PROBE_ACTIVITY} --es show quadrants")
    time.sleep(SETTLE_SECONDS)
    picture = screencap(guest)
    if options.keep:
        save_ppm(picture, options.keep / "webview.ppm")
    top, bottom = PAGE
    colours = quadrant_colours(picture, top, bottom)
    found = " ".join("(%d,%d,%d)" % tuple(round(v) for v in colour) for colour in colours)
    report("webview", all(near(c, w) for c, w in zip(colours, QUADRANTS)), f"quadrants {found}", results)

    # A screen recording mirrors the display through a virtual display.
    width, height = picture.width // 2 // 2 * 2, picture.height // 2 // 2 * 2
    remote = "/data/local/tmp/capture-frames.raw"
    guest.shell(f"rm -f {remote}")
    # A recording of frames has no time limit of its own: an interrupt ends it, as Ctrl-C does.
    guest.shell(f"timeout -s INT 4 screenrecord --size {width}x{height} --output-format=raw-frames {remote}",
                check=False, timeout=60)
    with tempfile.TemporaryDirectory() as directory:
        local = pathlib.Path(directory) / "frames.raw"
        guest.run("pull", remote, str(local), timeout=120)
        data = local.read_bytes()
    guest.shell(f"rm -f {remote}")
    frame = width * height * 3
    if len(data) < frame:
        report("mirror", False, f"screenrecord wrote {len(data)} bytes, less than a {width}x{height} frame", results)
    else:
        last = Picture(width, height, 3, data[(len(data) // frame - 1) * frame:(len(data) // frame) * frame])
        if options.keep:
            save_ppm(last, options.keep / "mirror.ppm")
        colours = quadrant_colours(last, top, bottom)
        found = " ".join("(%d,%d,%d)" % tuple(round(v) for v in colour) for colour in colours)
        # screenrecord reads its frames back with glReadPixels, bottom row first.
        upright = all(near(c, w) for c, w in zip(colours, QUADRANTS))
        flipped = all(near(c, w) for c, w in zip(colours, QUADRANTS[2:] + QUADRANTS[:2]))
        report("mirror", upright or flipped,
               f"{len(data) // frame} frames, last quadrants {found}{' (rows bottom first)' if flipped else ''}",
               results)
    guest.shell(f"am force-stop {PROBE}")


def check_idle(guest: Guest, options: argparse.Namespace, results: dict[str, bool]) -> None:
    guest.shell("input keyevent KEYCODE_HOME")
    time.sleep(SETTLE_SECONDS)
    guest.run("logcat", "-c")
    time.sleep(options.idle_seconds)
    log = guest.run("logcat", "-d", "-s", "HostCapture:*", timeout=60).decode(errors="replace")
    asked = [line for line in log.splitlines() if "Capture:" in line or "Mirror:" in line]
    report("idle", not asked, f"{len(asked)} capture lines in {options.idle_seconds} s idle", results)


def run(options: argparse.Namespace) -> int:
    guest = Guest(options.adb, options.serial)
    if guest.shell("getprop sys.boot_completed").strip() != "1":
        raise Failure(f"{options.serial} has not completed its boot")
    if options.keep:
        options.keep.mkdir(parents=True, exist_ok=True)
    results: dict[str, bool] = {}
    check_home(guest, options, results)
    if options.probe_apk:
        check_webview(guest, options, results)
    else:
        print("check webview skip no --probe-apk", flush=True)
    check_idle(guest, options, results)
    if options.before:
        print("before: the results describe a guest without the topic", flush=True)
        return 0
    failed = [name for name, ok in results.items() if not ok]
    if failed:
        print(f"failed: {', '.join(failed)}", flush=True)
        return 1
    return 0


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--serial", required=True)
    parser.add_argument("--adb", default="adb")
    parser.add_argument("--probe-apk", type=pathlib.Path,
                        help="the WebView probe (tests/integration/android/webview), for the webview and mirror checks")
    parser.add_argument("--host-screenshot",
                        help="a command that writes the host's screenshot as BMP to {path}, e.g. "
                             "'xcrun simctl io DEVICE screenshot --type=bmp {path}'")
    parser.add_argument("--keep", type=pathlib.Path, help="a folder for the captures, as PPM")
    parser.add_argument("--idle-seconds", type=int, default=20)
    parser.add_argument("--before", action="store_true",
                        help="report only, for a guest without the capture topic")
    options = parser.parse_args(argv)
    try:
        return run(options)
    except Failure as failure:
        print(f"error: {failure}", file=sys.stderr, flush=True)
        return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
