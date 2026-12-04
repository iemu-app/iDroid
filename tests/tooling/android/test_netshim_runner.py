#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""The network runner without a guest: its verdict on results of the shape the probes write, and its comparison
with a baseline.

run_android_netshim.py runs the network probes (tests/integration/android/netshim) on a running guest. The cases
here hold its verdict to a guest whose one Wi-Fi network works and to the ways one can fail, and its comparison to
the fields an application sees.
"""

from __future__ import annotations

__import__("sys").dont_write_bytecode = True

import copy
import importlib.util
import sys
import unittest
from pathlib import Path

TESTS = Path(__file__).resolve().parents[2]
INTEGRATION = TESTS / "integration/android"
SPEC = importlib.util.spec_from_file_location("run_android_netshim", INTEGRATION / "run_android_netshim.py")
assert SPEC is not None and SPEC.loader is not None
runner = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = runner
SPEC.loader.exec_module(runner)

PROBE = INTEGRATION / "netshim/app"


def wifi_info() -> dict:
    return {"ssid": "<unknown ssid>", "bssid": "02:00:00:00:00:00", "rssi": -50, "linkSpeed": 54,
            "frequency": 2437, "networkId": 0, "ipAddress": "192.0.2.16", "macAddress": "02:00:00:00:00:00",
            "supplicantState": "COMPLETED", "hiddenSsid": False, "securityType": 0, "wifiStandard": 1}


def working() -> dict:
    """A result of the probe on a guest whose network works."""
    return {
        "package": runner.PACKAGE,
        "internetPermission": True,
        "network": {
            "active": "100", "metered": False, "restrictBackground": 1, "allNetworks": 1, "defaultProxy": None,
            "activeInfo": {"type": 1, "typeName": "WIFI", "subtype": 0, "subtypeName": "", "state": "CONNECTED",
                           "detailedState": "CONNECTED", "extraInfo": None, "connected": True, "available": True,
                           "roaming": False},
            "wifiInfo": {"type": 1, "typeName": "WIFI", "connected": True},
            "capabilities": {"transports": [1], "capabilities": [11, 12, 13, 14, 15, 16, 18, 19, 20, 21, 28],
                             "validated": True, "notMetered": True, "upKbps": 54000, "downKbps": 54000,
                             "signalStrength": -50, "ownerUid": -1,
                             "transportInfoClass": "android.net.wifi.WifiInfo", "transportWifi": wifi_info()},
            "linkProperties": {"interfaceName": "wlan0", "addresses": ["fe80::1/64", "192.0.2.16/24"],
                               "routes": ["0.0.0.0/0 -> 192.0.2.1 wlan0 mtu 0", "192.0.2.0/24 -> 0.0.0.0 wlan0 mtu 0"],
                               "dnsServers": ["10.255.255.254"], "domains": None, "mtu": 1500,
                               "privateDnsActive": False, "privateDnsServerName": None, "httpProxy": None,
                               "nat64Prefix": None},
        },
        "interfaces": {"names": ["lo", "wlan0"], "wlan0": ["fe80::1%wlan0", "192.0.2.16"], "wlan0Up": True},
        "dns": {
            "www.google.com": {"addresses": ["192.0.2.100"], "ms": 20},
            "example.com": {"addresses": ["192.0.2.101"], "ms": 20},
            "localhost": {"addresses": ["127.0.0.1"], "ms": 1},
            "no-such-name.invalid": {"error": "java.net.UnknownHostException: no address", "ms": 20},
            "resolverApi": {"answer": "rcode 0: 192.0.2.101", "error": None},
        },
        "http": {
            "http://connectivitycheck.gstatic.com/generate_204": {"code": 204, "bytes": 0, "ms": 50},
            "https://www.google.com/generate_204": {"code": 204, "bytes": 0, "ms": 80},
            "https://example.com/": {"code": 200, "bytes": 1256, "ms": 90},
        },
        "udp": {"8.8.8.8": {"bytes": 56, "sameId": True, "ms": 10}, "1.1.1.1": {"bytes": 56, "sameId": True, "ms": 10}},
        "tcp": {"connected": True, "local": "192.0.2.16", "ms": 10},
        "wifi": {"present": True, "enabled": True, "state": 3, "connectionInfo": wifi_info(), "dhcpInfo": "ipaddr",
                 "scanResults": 0, "configuredNetworks": 0, "maxSignalLevel": 4, "signalLevelOfMinus60": 3,
                 "is5GHzBandSupported": False, "isScanAlwaysAvailable": False, "startScan": False,
                 "supportedFeatures": "false/false"},
    }


def refused() -> dict:
    """A result of the probe without the INTERNET permission."""
    result = working()
    result["package"] = runner.NONET_PACKAGE
    result["internetPermission"] = False
    error = "java.net.SocketException: Permission denied"
    result["tcp"] = {"error": error, "ms": 1}
    result["udp"] = {server: {"error": error, "ms": 1} for server in ("8.8.8.8", "1.1.1.1")}
    for name in ("www.google.com", "example.com"):
        result["dns"][name] = {"error": "java.net.UnknownHostException: no address", "ms": 1}
    return result


def watched(*flips: bool) -> dict:
    events = [{"ms": 50, "kind": "available"}]
    events += [{"ms": 50, "kind": "capabilities", "notMetered": True, "validated": True}]
    events += [{"ms": 7000 + 1000 * index, "kind": "capabilities", "notMetered": flip, "validated": True}
               for index, flip in enumerate(flips)]
    return {"seconds": runner.WATCH_SECONDS, "events": events}


def verdict(result: dict, nonet: dict, watch: dict, metered: str = "no") -> dict[str, bool]:
    return {name: passed for name, passed, _ in runner.cases(result, nonet, watch, metered)}


class Verdict(unittest.TestCase):
    def test_a_working_guest_passes_every_case(self) -> None:
        failed = [name for name, passed in verdict(working(), refused(), watched(False, True)).items() if not passed]
        self.assertEqual(failed, [])

    def test_each_failure_fails_its_case(self) -> None:
        def broken(change, case: str, nonet: bool = False, watch: dict | None = None, metered: str = "no") -> None:
            result, refusal = working(), refused()
            change(refusal if nonet else result)
            outcome = verdict(result, refusal, watch or watched(False, True), metered)
            self.assertIn(case, outcome)
            self.assertFalse(outcome[case], case)

        def put(path, value):
            def change(result):
                node = result
                for key in path[:-1]:
                    node = node[key]
                node[path[-1]] = value
            return change

        broken(put(("network", "capabilities", "validated"), False), "validated")
        broken(put(("network", "capabilities", "transports"), [1, 4]), "Wi-Fi transport only")
        broken(put(("network", "activeInfo", "typeName"), "ETHERNET"), "legacy type WIFI")
        broken(put(("network", "linkProperties", "dnsServers"), ["8.8.8.8"]), "link properties")
        broken(put(("interfaces", "wlan0"), ["fe80::1%wlan0"]), "wlan0 holds the address")
        broken(put(("dns", "example.com"), {"error": "x"}), "DNS of public names")
        broken(put(("dns", "no-such-name.invalid"), {"addresses": ["192.0.2.1"]}), "an unknown name fails")
        broken(put(("dns", "resolverApi", "answer"), None), "DnsResolver API")
        broken(put(("http", "http://connectivitycheck.gstatic.com/generate_204", "code"), 302), "HTTP")
        broken(put(("http", "https://example.com/", "code"), 403), "HTTPS")
        broken(put(("udp", "1.1.1.1", "sameId"), False), "UDP")
        broken(put(("tcp", "connected"), False), "TCP")
        broken(put(("wifi", "connectionInfoError"), "java.lang.NullPointerException: x"), "WifiManager answers")
        broken(put(("wifi", "enabled"), False), "Wi-Fi enabled")
        broken(put(("wifi", "connectionInfo", "supplicantState"), "DISCONNECTED"), "connection info")
        broken(put(("tcp",), {"connected": True}), "no INTERNET: sockets refused", nonet=True)
        broken(put(("dns", "example.com"), {"addresses": ["192.0.2.101"]}), "no INTERNET: names refused", nonet=True)
        broken(put(("network", "metered"), True), "metered as the host says")
        broken(lambda result: None, "metered as the host says", metered="yes")
        broken(lambda result: None, "callback on the metered change", watch=watched())
        broken(lambda result: None, "callback on the metered change", watch=watched(False))

    def test_any_metered_state_is_accepted_when_asked(self) -> None:
        self.assertNotIn("metered as the host says", verdict(working(), refused(), watched(False, True), "any"))


class Baseline(unittest.TestCase):
    def test_the_same_network_has_no_difference(self) -> None:
        self.assertEqual(runner.compare(working(), working()), [])

    def test_a_difference_names_its_field(self) -> None:
        after = copy.deepcopy(working())
        after["network"]["capabilities"]["signalStrength"] = -60
        after["wifi"]["connectionInfo"]["frequency"] = 5240
        differences = runner.compare(after, working())
        self.assertIn("network.capabilities.signalStrength: -50 -> -60", differences)
        self.assertIn("wifi.connectionInfo: ", "\n".join(differences))


class Probe(unittest.TestCase):
    def test_the_two_manifests_differ_only_in_package_label_and_internet(self) -> None:
        main = (PROBE / "AndroidManifest.xml").read_text()
        nonet = (PROBE / "AndroidManifest-nonet.xml").read_text()
        self.assertIn('android.permission.INTERNET', main)
        self.assertNotIn('android.permission.INTERNET', nonet)
        self.assertIn(f'package="{runner.PACKAGE}"', main)
        self.assertIn(f'package="{runner.NONET_PACKAGE}"', nonet)
        self.assertIn(f'android:name="{runner.ACTIVITY}"', main)
        self.assertIn(f'android:name="{runner.ACTIVITY}"', nonet)


if __name__ == "__main__":
    unittest.main()
