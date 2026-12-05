# Android network probe

`AndariumNetshimProbe` is an application that reports what an ordinary
application sees of the device's network: the active network's capabilities,
link properties and legacy information, the interfaces, name resolution
(public names, `localhost`, a name that does not exist and the `DnsResolver`
API), HTTP, HTTPS, UDP and TCP, and every `WifiManager` query it makes. It
writes `files/result.json`; with `--es phase watch --ei seconds N` it records
the default network's callbacks for N seconds in `files/watch.json` instead.
With `--es phase vpn` it asks for VPN consent and, once given, brings up a
tunnel for itself alone, routed to 192.0.2.0/24 with the name server
192.0.2.53, and reads its own datagram out of it (`ProbeVpnService`);
`files/vpn.json` holds the answer and what the tunnel carried. With
`--es phase webview --ei seconds N` it shows a WebView for N seconds and writes
`files/webview.json`.
Read them with `adb exec-out run-as org.example.andarium.netshimprobe cat
files/result.json`. Every check records what it throws instead of failing.

`AndariumNetshimProbeNoNet` is the same code without the INTERNET permission
(package `org.example.andarium.netshimprobe.nonet`), for the refusals such an
application gets.

`tests/integration/android/run_android_netshim.py` drives both on a running
guest (`--serial`). Build them without Soong, from an Android source tree's
prebuilts: `build-apk.sh ANDROID_ROOT OUTPUT_DIR` signs them with the AOSP test
key. They are not product packages and are never installed in a release image.
