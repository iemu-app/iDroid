#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""The network runner without a guest: its verdict on results of the shape the probes write, and its comparison
with a baseline.

run_android_netshim.py runs the network probes (tests/integration/android/netshim) on a running guest. The cases
here hold its verdict, in each network mode, to a guest whose one Wi-Fi network works (or, without a network, that
has none) and to the ways one can fail, its reading of the VPN consent screen, and its comparison to the fields an
application sees.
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


def verdict(result: dict, nonet: dict, watch: dict, metered: str = "no", mode: str = "host") -> dict[str, bool]:
    return {name: passed for name, passed, _ in runner.network_cases(result, nonet, watch, mode, metered)}


def offline() -> dict:
    """A result of the probe in a boot without a network."""
    result = working()
    error = "java.net.ConnectException: Network is unreachable"
    result["network"] = {"active": None, "metered": True, "restrictBackground": 1, "allNetworks": 0,
                         "defaultProxy": None, "activeInfo": None, "wifiInfo": None}
    result["interfaces"] = {"names": ["lo"]}
    for name in ("www.google.com", "example.com"):
        result["dns"][name] = {"error": "java.net.UnknownHostException: no address", "ms": 1}
    result["http"] = {url: {"error": error, "ms": 1} for url in result["http"]}
    result["udp"] = {server: {"error": error, "ms": 1} for server in ("8.8.8.8", "1.1.1.1")}
    result["tcp"] = {"error": error, "ms": 1}
    result["wifi"].update({"enabled": False, "state": runner.WIFI_STATE_DISABLED, "configuredNetworks": 0,
                           "scanResults": 0})
    return result


def offline_verdict(result: dict, nonet: dict) -> dict[str, bool]:
    return {name: passed for name, passed, _ in runner.no_network_cases(result, nonet)}


def consent(answer: str, tapped: bool, **found) -> dict:
    return {"consentComponent": runner.VPN_CONSENT, "consent": answer, "runnerTapped": tapped, **found}


def vpn_verdict(found: dict, mode: str) -> dict[str, bool]:
    return {name: passed for name, passed, _ in runner.vpn_cases(found, mode)}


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

    def test_the_guests_own_stack_takes_the_name_server_of_its_lease(self) -> None:
        result = working()
        result["network"]["linkProperties"]["dnsServers"] = ["10.0.2.3"]
        self.assertTrue(verdict(result, refused(), watched(False, True), mode="tproxy")["link properties"])
        self.assertFalse(verdict(result, refused(), watched(False, True), mode="host")["link properties"])
        result["network"]["linkProperties"]["dnsServers"] = []
        self.assertFalse(verdict(result, refused(), watched(False, True), mode="tproxy")["link properties"])


class NoNetwork(unittest.TestCase):
    def test_a_guest_without_a_network_passes_every_case(self) -> None:
        nonet = offline()
        nonet["package"], nonet["internetPermission"] = runner.NONET_PACKAGE, False
        failed = [name for name, passed in offline_verdict(offline(), nonet).items() if not passed]
        self.assertEqual(failed, [])

    def test_anything_that_reaches_out_fails_its_case(self) -> None:
        def broken(change, case: str) -> None:
            result = offline()
            change(result)
            outcome = offline_verdict(result, refused())
            self.assertFalse(outcome[case], case)

        broken(lambda r: r["network"].update(active="100", allNetworks=1), "no active network")
        broken(lambda r: r["interfaces"].update(names=["lo", "wlan0"]), "loopback only, no wlan0")
        broken(lambda r: r["dns"].update({"example.com": {"addresses": ["192.0.2.101"]}}), "public names fail")
        broken(lambda r: r.update(tcp={"connected": True}), "HTTP and TCP fail")
        broken(lambda r: r["wifi"].update(enabled=True, state=runner.WIFI_STATE_ENABLED), "Wi-Fi disabled")
        broken(lambda r: r["wifi"].update(configuredNetworks=1), "Wi-Fi disabled")
        broken(lambda r: r["wifi"].update(scanResultsError="java.lang.NullPointerException: x"), "WifiManager answers")


class Vpn(unittest.TestCase):
    def test_the_hosts_network_and_none_decline_at_once(self) -> None:
        for mode in ("host", "null"):
            self.assertTrue(all(vpn_verdict(consent("declined", False), mode).values()), mode)
            self.assertFalse(vpn_verdict(consent("allowed", False), mode)["VPN consent declined at once"], mode)
            self.assertFalse(vpn_verdict(consent("declined", True), mode)["VPN consent declined at once"], mode)
        other = consent("declined", False, consentComponent="com.android.vpndialogs/.ConfirmDialog")
        self.assertFalse(vpn_verdict(other, "host")["the iDroid consent screen"])

    def test_the_guests_own_stack_asks_and_carries_the_tunnel(self) -> None:
        found = consent("allowed", True, established=True, vpnNetwork=True, vpnInterface="tun0", tunnelCarried=True)
        self.assertTrue(all(vpn_verdict(found, "tproxy").values()))
        for change, case in (
                ({"consent": "declined"}, "VPN consent asked and given"),
                ({"runnerTapped": False}, "VPN consent asked and given"),
                ({"vpnInterface": "wlan0"}, "tunnel up as a VPN network"),
                ({"established": False}, "tunnel up as a VPN network"),
                ({"tunnelCarried": False}, "the tunnel carries the probe's datagram")):
            self.assertFalse(vpn_verdict({**found, **change}, "tproxy")[case], case)

    def test_the_allow_button_is_found_on_the_consent_screen_only(self) -> None:
        screen = ('<hierarchy><node index="0" text="Allow" resource-id="android:id/button1" '
                  'package="app.iemu.idroid.host" bounds="[600,1200][900,1300]" /></hierarchy>')
        other = screen.replace("app.iemu.idroid.host", "com.example.other")

        class Adb:
            def __init__(self, dump: str) -> None:
                self.dump = dump

        original = runner.adb
        try:
            runner.adb = lambda args, *command, check=True: args.dump
            self.assertEqual(runner.allow_button(Adb(screen)), (750, 1250))
            self.assertIsNone(runner.allow_button(Adb(other)))
            self.assertIsNone(runner.allow_button(Adb("")))
        finally:
            runner.adb = original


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


class HostServicesSeen(unittest.TestCase):
    UIDS = {runner.PACKAGE: "10123", runner.NONET_PACKAGE: "10124"}

    def seen(self, **change) -> dict:
        seen = {"webview.create": [{"t": "webview.create", "id": 65536, "uid": 10123, "internet": True},
                                   {"t": "webview.create", "id": 65537, "uid": 10124, "internet": False}],
                "net.dns": [{"t": "net.dns", "default": ["10.255.255.254"], "vpns": []},
                            {"t": "net.dns", "default": ["10.255.255.254"],
                             "vpns": [{"dns": [runner.VPN_NAME_SERVER], "uids": [[10123, 10123]]}]}]}
        seen.update(change)
        return seen

    def verdict(self, seen: dict, mode: str = "host", result: dict | None = None) -> dict[str, bool]:
        return {name: passed for name, passed, _ in
                runner.host_services_cases(seen, result or working(), mode, self.UIDS)}

    def test_what_the_guest_says_passes(self) -> None:
        for mode in ("host", "tproxy"):
            self.assertTrue(all(self.verdict(self.seen(), mode).values()), mode)
        self.assertNotIn("net.dns names the probe's VPN for its uid", self.verdict(self.seen(), "host"))
        offline = self.seen(**{"net.dns": [{"t": "net.dns", "default": [], "vpns": []}]})
        self.assertTrue(all(self.verdict(offline, "null").values()))

    def test_each_omission_fails_its_case(self) -> None:
        creates = self.seen()["webview.create"]
        for change, case in (
                ({"webview.create": creates[1:]}, "WebView of an application with INTERNET"),
                ({"webview.create": [dict(creates[0]), dict(creates[1], internet=True)]},
                 "WebView of an application without INTERNET"),
                ({"webview.create": [dict(creates[0]), {key: value for key, value in creates[1].items()
                                                        if key != "internet"}]},
                 "WebView of an application without INTERNET"),
                ({"net.dns": []}, "net.dns names the default network's servers"),
                ({"net.dns": [{"t": "net.dns", "default": ["8.8.8.8"], "vpns": []}]},
                 "net.dns names the default network's servers"),
                ({"net.dns": [{"t": "net.dns", "default": ["10.255.255.254"],
                               "vpns": [{"dns": [runner.VPN_NAME_SERVER], "uids": [[10124, 10124]]}]}]},
                 "net.dns names the probe's VPN for its uid")):
            self.assertFalse(self.verdict(self.seen(**change), "tproxy")[case], case)


class HostServicesEnd(unittest.TestCase):
    def test_it_offers_its_capabilities_and_keeps_what_the_guest_sends(self) -> None:
        import json
        import socket
        import struct
        import time

        server = socket.create_server(("127.0.0.1", 0))
        port = server.getsockname()[1]
        host = runner.HostServices(port)
        guest, _ = server.accept()
        try:
            lengths = guest.recv(8, socket.MSG_WAITALL)
            header_length, body_length = struct.unpack("<II", lengths)
            hello = json.loads(guest.recv(header_length, socket.MSG_WAITALL))
            self.assertEqual(hello, {"t": "hello", "v": 1, "caps": list(runner.HOST_CAPABILITIES)})
            self.assertEqual(body_length, 0)
            for header, body in (({"t": "hello", "v": 1, "caps": ["net.dns"]}, b""),
                                 ({"t": "net.dns", "default": ["10.255.255.254"], "vpns": []}, b"x")):
                encoded = json.dumps(header).encode()
                guest.sendall(struct.pack("<II", len(encoded), len(body)) + encoded + body)
            deadline = time.monotonic() + 5
            while not host.of("net.dns") and time.monotonic() < deadline:
                time.sleep(0.01)
            self.assertEqual(host.of("net.dns"), [{"t": "net.dns", "default": ["10.255.255.254"], "vpns": []}])
        finally:
            host.close()
            guest.close()
            server.close()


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
        # Only the probe with the network brings a tunnel up, behind the permission only the system holds.
        self.assertIn('android:permission="android.permission.BIND_VPN_SERVICE"', main)
        # The webview phase is the probe's own; the host learns its uid and INTERNET from the provider.
        source = (PROBE / "src/org/example/andarium/netshimprobe/ProbeActivity.java").read_text()
        self.assertIn('"webview".equals(phase)', source)
        self.assertNotIn("ProbeVpnService", nonet)


if __name__ == "__main__":
    unittest.main()
