// SPDX-License-Identifier: Apache-2.0
package org.example.andarium.netshimprobe;

import android.Manifest;
import android.app.Activity;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.net.ConnectivityManager;
import android.net.DnsResolver;
import android.net.LinkAddress;
import android.net.LinkProperties;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.net.NetworkInfo;
import android.net.ProxyInfo;
import android.net.RouteInfo;
import android.net.TransportInfo;
import android.net.VpnService;
import android.net.wifi.WifiInfo;
import android.net.wifi.WifiManager;
import android.os.Bundle;
import android.os.CancellationSignal;
import android.os.SystemClock;
import android.util.Log;
import android.webkit.WebView;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.DatagramPacket;
import java.net.DatagramSocket;
import java.net.HttpURLConnection;
import java.net.Inet4Address;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.net.NetworkInterface;
import java.net.Socket;
import java.net.URL;
import java.nio.charset.StandardCharsets;
import java.util.Collections;
import java.util.List;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.Executor;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicReference;

/**
 * Reports what an ordinary application sees of the device's network, as JSON in files/result.json
 * (phase "basic", the default) or files/watch.json (phase "watch": the default network's
 * callbacks for `seconds` seconds). Phase "vpn" asks for VPN consent (VpnService.prepare) and,
 * once given, has {@link ProbeVpnService} bring a tunnel up; files/vpn.json says what the consent
 * screen answered and what the tunnel carried. Phase "webview" makes a WebView, which the iDroid
 * provider announces to the host with the application's uid and INTERNET permission, keeps it for
 * `seconds` seconds and writes files/webview.json. Every check catches what it throws and records it:
 * an exception is a finding, not a failure of the probe. The same code built without the INTERNET
 * permission (package org.example.andarium.netshimprobe.nonet) shows what such an application is
 * refused.
 */
public final class ProbeActivity extends Activity {
    private static final String TAG = "NetshimProbe";
    private static final int TIMEOUT_MS = 10_000;
    private static final String[] PUBLIC_NAMES = {"www.google.com", "example.com"};
    private static final String MISSING_NAME = "no-such-name.invalid";
    private static final String HTTP_URL = "http://connectivitycheck.gstatic.com/generate_204";
    private static final String[] HTTPS_URLS = {
        "https://www.google.com/generate_204", "https://example.com/",
    };
    private static final String[] UDP_SERVERS = {"8.8.8.8", "1.1.1.1"};
    private static final String TCP_HOST = "1.1.1.1";
    private static final int VPN_CONSENT_REQUEST = 1;

    private long mConsentAsked;
    private JSONObject mVpn;

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        final String phase = getIntent().getStringExtra("phase");
        final int seconds = getIntent().getIntExtra("seconds", 20);
        if ("vpn".equals(phase)) {
            askForVpn();
            return;
        }
        if ("webview".equals(phase)) {
            showWebView(seconds);
            return;
        }
        new Thread(() -> {
            JSONObject result;
            String name = "result.json";
            try {
                if ("watch".equals(phase)) {
                    name = "watch.json";
                    result = watch(seconds);
                } else {
                    result = basic();
                }
            } catch (Throwable e) {
                result = new JSONObject();
                put(result, "probeError", String.valueOf(e));
            }
            write(name, result);
            runOnUiThread(this::finish);
        }, "netshim-probe").start();
    }

    /** A WebView for `seconds` seconds; webview.json says whether one was made. */
    private void showWebView(int seconds) {
        final JSONObject out = new JSONObject();
        final WebView view;
        try {
            view = new WebView(this);
            setContentView(view);
            put(out, "created", true);
        } catch (Throwable e) {
            put(out, "created", false);
            put(out, "error", failure(e));
            write(this, "webview.json", out);
            finish();
            return;
        }
        new android.os.Handler(getMainLooper()).postDelayed(() -> {
            view.destroy();
            write(this, "webview.json", out);
            finish();
        }, seconds * 1000L);
    }

    /** Asks for VPN consent as a VPN application does; the answer comes to onActivityResult. */
    private void askForVpn() {
        mVpn = new JSONObject();
        final Intent consent;
        try {
            consent = VpnService.prepare(this);
        } catch (Throwable e) {
            put(mVpn, "prepareError", failure(e));
            vpnDone();
            return;
        }
        if (consent == null) {
            put(mVpn, "consent", "already");
            startVpn();
            return;
        }
        put(mVpn, "consentComponent",
                consent.getComponent() == null ? null : consent.getComponent().flattenToShortString());
        mConsentAsked = SystemClock.elapsedRealtime();
        try {
            startActivityForResult(consent, VPN_CONSENT_REQUEST);
        } catch (Throwable e) {
            put(mVpn, "consentError", failure(e));
            vpnDone();
        }
    }

    @Override
    protected void onActivityResult(int requestCode, int resultCode, Intent data) {
        if (requestCode != VPN_CONSENT_REQUEST || mVpn == null) return;
        put(mVpn, "consent", resultCode == RESULT_OK ? "allowed" : "declined");
        put(mVpn, "consentMs", SystemClock.elapsedRealtime() - mConsentAsked);
        if (resultCode == RESULT_OK) {
            startVpn();
        } else {
            vpnDone();
        }
    }

    /** The service brings the tunnel up and writes vpn.json with what this phase found. */
    private void startVpn() {
        try {
            startService(new Intent(this, ProbeVpnService.class)
                    .putExtra(ProbeVpnService.EXTRA_FOUND, mVpn.toString()));
        } catch (Throwable e) {
            put(mVpn, "serviceError", failure(e));
            vpnDone();
            return;
        }
        finish();
    }

    private void vpnDone() {
        write(this, "vpn.json", mVpn);
        finish();
    }

    private void write(String name, JSONObject result) {
        write(this, name, result);
    }

    static void write(Context context, String name, JSONObject result) {
        final File file = new File(context.getFilesDir(), name);
        final File partial = new File(context.getFilesDir(), name + ".partial");
        try (OutputStream out = new FileOutputStream(partial)) {
            out.write(result.toString(1).getBytes(StandardCharsets.UTF_8));
        } catch (IOException | JSONException e) {
            Log.e(TAG, "cannot write " + name, e);
            return;
        }
        if (!partial.renameTo(file)) Log.e(TAG, "cannot rename " + partial);
    }

    static void put(JSONObject object, String key, Object value) {
        try {
            object.put(key, value == null ? JSONObject.NULL : value);
        } catch (JSONException e) {
            throw new IllegalStateException(e);
        }
    }

    static String failure(Throwable e) {
        return e.getClass().getName() + ": " + e.getMessage();
    }

    private JSONObject basic() {
        final JSONObject result = new JSONObject();
        put(result, "package", getPackageName());
        put(result, "internetPermission",
                checkSelfPermission(Manifest.permission.INTERNET) == PackageManager.PERMISSION_GRANTED);
        put(result, "network", network());
        put(result, "interfaces", interfaces());
        put(result, "dns", dns());
        put(result, "http", http());
        put(result, "udp", udp());
        put(result, "tcp", tcp());
        put(result, "wifi", wifi());
        return result;
    }

    private JSONObject network() {
        final JSONObject out = new JSONObject();
        try {
            final ConnectivityManager cm = getSystemService(ConnectivityManager.class);
            final Network active = cm.getActiveNetwork();
            put(out, "active", active == null ? null : active.toString());
            put(out, "metered", cm.isActiveNetworkMetered());
            put(out, "restrictBackground", cm.getRestrictBackgroundStatus());
            put(out, "allNetworks", cm.getAllNetworks().length);
            final ProxyInfo proxy = cm.getDefaultProxy();
            put(out, "defaultProxy", proxy == null ? null : proxy.toString());
            put(out, "activeInfo", networkInfo(cm.getActiveNetworkInfo()));
            put(out, "wifiInfo", networkInfo(cm.getNetworkInfo(ConnectivityManager.TYPE_WIFI)));
            if (active != null) {
                put(out, "capabilities", capabilities(cm.getNetworkCapabilities(active)));
                put(out, "linkProperties", linkProperties(cm.getLinkProperties(active)));
            }
        } catch (Throwable e) {
            put(out, "error", failure(e));
        }
        return out;
    }

    @SuppressWarnings("deprecation")
    private static JSONObject networkInfo(NetworkInfo info) {
        if (info == null) return null;
        final JSONObject out = new JSONObject();
        put(out, "type", info.getType());
        put(out, "typeName", info.getTypeName());
        put(out, "subtype", info.getSubtype());
        put(out, "subtypeName", info.getSubtypeName());
        put(out, "state", String.valueOf(info.getState()));
        put(out, "detailedState", String.valueOf(info.getDetailedState()));
        put(out, "extraInfo", info.getExtraInfo());
        put(out, "connected", info.isConnected());
        put(out, "available", info.isAvailable());
        put(out, "roaming", info.isRoaming());
        return out;
    }

    static JSONObject capabilities(NetworkCapabilities nc) {
        if (nc == null) return null;
        final JSONObject out = new JSONObject();
        final JSONArray transports = new JSONArray();
        for (int transport = 0; transport < 16; transport++) {
            if (nc.hasTransport(transport)) transports.put(transport);
        }
        put(out, "transports", transports);
        final JSONArray capabilities = new JSONArray();
        for (int capability : nc.getCapabilities()) capabilities.put(capability);
        put(out, "capabilities", capabilities);
        put(out, "validated", nc.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED));
        put(out, "notMetered", nc.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED));
        put(out, "upKbps", nc.getLinkUpstreamBandwidthKbps());
        put(out, "downKbps", nc.getLinkDownstreamBandwidthKbps());
        put(out, "signalStrength", nc.getSignalStrength());
        put(out, "ownerUid", nc.getOwnerUid());
        final TransportInfo info = nc.getTransportInfo();
        put(out, "transportInfoClass", info == null ? null : info.getClass().getName());
        if (info instanceof WifiInfo) put(out, "transportWifi", wifiInfo((WifiInfo) info));
        put(out, "text", nc.toString());
        return out;
    }

    private static JSONObject linkProperties(LinkProperties lp) {
        if (lp == null) return null;
        final JSONObject out = new JSONObject();
        put(out, "interfaceName", lp.getInterfaceName());
        final JSONArray addresses = new JSONArray();
        for (LinkAddress address : lp.getLinkAddresses()) addresses.put(address.toString());
        put(out, "addresses", addresses);
        final JSONArray routes = new JSONArray();
        for (RouteInfo route : lp.getRoutes()) routes.put(route.toString());
        put(out, "routes", routes);
        final JSONArray dns = new JSONArray();
        for (InetAddress server : lp.getDnsServers()) dns.put(server.getHostAddress());
        put(out, "dnsServers", dns);
        put(out, "domains", lp.getDomains());
        put(out, "mtu", lp.getMtu());
        put(out, "privateDnsActive", lp.isPrivateDnsActive());
        put(out, "privateDnsServerName", lp.getPrivateDnsServerName());
        put(out, "httpProxy", lp.getHttpProxy() == null ? null : lp.getHttpProxy().toString());
        put(out, "nat64Prefix", lp.getNat64Prefix() == null ? null : lp.getNat64Prefix().toString());
        put(out, "text", lp.toString());
        return out;
    }

    private static JSONObject wifiInfo(WifiInfo info) {
        final JSONObject out = new JSONObject();
        put(out, "ssid", info.getSSID());
        put(out, "bssid", info.getBSSID());
        put(out, "rssi", info.getRssi());
        put(out, "linkSpeed", info.getLinkSpeed());
        put(out, "frequency", info.getFrequency());
        put(out, "networkId", info.getNetworkId());
        put(out, "ipAddress", ipv4(info.getIpAddress()));
        put(out, "macAddress", info.getMacAddress());
        put(out, "supplicantState", String.valueOf(info.getSupplicantState()));
        put(out, "hiddenSsid", info.getHiddenSSID());
        put(out, "securityType", info.getCurrentSecurityType());
        put(out, "wifiStandard", info.getWifiStandard());
        return out;
    }

    private static String ipv4(int address) {
        return (address & 0xff) + "." + (address >> 8 & 0xff) + "." + (address >> 16 & 0xff) + "."
                + (address >> 24 & 0xff);
    }

    private static JSONObject interfaces() {
        final JSONObject out = new JSONObject();
        try {
            final JSONArray names = new JSONArray();
            for (NetworkInterface iface : Collections.list(NetworkInterface.getNetworkInterfaces())) {
                names.put(iface.getName());
            }
            put(out, "names", names);
            final NetworkInterface wlan = NetworkInterface.getByName("wlan0");
            if (wlan != null) {
                final JSONArray addresses = new JSONArray();
                for (InetAddress address : Collections.list(wlan.getInetAddresses())) {
                    addresses.put(address.getHostAddress());
                }
                put(out, "wlan0", addresses);
                put(out, "wlan0Up", wlan.isUp());
                put(out, "wlan0Mtu", wlan.getMTU());
            }
        } catch (Throwable e) {
            put(out, "error", failure(e));
        }
        return out;
    }

    private JSONObject dns() {
        final JSONObject out = new JSONObject();
        for (String name : PUBLIC_NAMES) put(out, name, lookup(name));
        put(out, "localhost", lookup("localhost"));
        put(out, MISSING_NAME, lookup(MISSING_NAME));
        put(out, "resolverApi", resolverQuery("example.com"));
        return out;
    }

    private static JSONObject lookup(String name) {
        final JSONObject out = new JSONObject();
        final long start = SystemClock.elapsedRealtime();
        try {
            final JSONArray addresses = new JSONArray();
            for (InetAddress address : InetAddress.getAllByName(name)) {
                addresses.put(address.getHostAddress());
            }
            put(out, "addresses", addresses);
        } catch (Throwable e) {
            put(out, "error", failure(e));
        }
        put(out, "ms", SystemClock.elapsedRealtime() - start);
        return out;
    }

    private JSONObject resolverQuery(String name) {
        final JSONObject out = new JSONObject();
        final CountDownLatch done = new CountDownLatch(1);
        final AtomicReference<String> answer = new AtomicReference<>();
        final AtomicReference<String> error = new AtomicReference<>();
        final Executor direct = Runnable::run;
        try {
            final Network network = getSystemService(ConnectivityManager.class).getActiveNetwork();
            DnsResolver.getInstance().query(network, name, DnsResolver.TYPE_A,
                    DnsResolver.FLAG_EMPTY, direct, new CancellationSignal(),
                    new DnsResolver.Callback<List<InetAddress>>() {
                        @Override
                        public void onAnswer(List<InetAddress> addresses, int rcode) {
                            final StringBuilder text = new StringBuilder("rcode " + rcode + ":");
                            for (InetAddress address : addresses) {
                                text.append(' ').append(address.getHostAddress());
                            }
                            answer.set(text.toString());
                            done.countDown();
                        }

                        @Override
                        public void onError(DnsResolver.DnsException e) {
                            error.set("code " + e.code + ": " + e.getMessage());
                            done.countDown();
                        }
                    });
            if (!done.await(TIMEOUT_MS, TimeUnit.MILLISECONDS)) error.set("no answer");
        } catch (Throwable e) {
            error.set(failure(e));
        }
        put(out, "answer", answer.get());
        put(out, "error", error.get());
        return out;
    }

    private static JSONObject http() {
        final JSONObject out = new JSONObject();
        put(out, HTTP_URL, fetch(HTTP_URL));
        for (String url : HTTPS_URLS) put(out, url, fetch(url));
        return out;
    }

    private static JSONObject fetch(String url) {
        final JSONObject out = new JSONObject();
        final long start = SystemClock.elapsedRealtime();
        HttpURLConnection connection = null;
        try {
            connection = (HttpURLConnection) new URL(url).openConnection();
            connection.setConnectTimeout(TIMEOUT_MS);
            connection.setReadTimeout(TIMEOUT_MS);
            connection.setInstanceFollowRedirects(false);
            put(out, "code", connection.getResponseCode());
            final InputStream body = connection.getResponseCode() < 400
                    ? connection.getInputStream() : connection.getErrorStream();
            long bytes = 0;
            if (body != null) {
                final byte[] buffer = new byte[8192];
                for (int n; (n = body.read(buffer)) > 0; ) bytes += n;
                body.close();
            }
            put(out, "bytes", bytes);
        } catch (Throwable e) {
            put(out, "error", failure(e));
        } finally {
            if (connection != null) connection.disconnect();
        }
        put(out, "ms", SystemClock.elapsedRealtime() - start);
        return out;
    }

    /** A DNS query for example.com's A record, sent over UDP to public servers directly. */
    private static JSONObject udp() {
        final JSONObject out = new JSONObject();
        for (String server : UDP_SERVERS) {
            final JSONObject one = new JSONObject();
            final long start = SystemClock.elapsedRealtime();
            try (DatagramSocket socket = new DatagramSocket()) {
                socket.setSoTimeout(TIMEOUT_MS);
                final byte[] query = dnsQuery("example.com");
                socket.send(new DatagramPacket(query, query.length,
                        InetAddress.getByAddress(addressBytes(server)), 53));
                final byte[] buffer = new byte[1500];
                final DatagramPacket reply = new DatagramPacket(buffer, buffer.length);
                socket.receive(reply);
                put(one, "bytes", reply.getLength());
                put(one, "sameId", reply.getLength() >= 2 && buffer[0] == query[0] && buffer[1] == query[1]);
            } catch (Throwable e) {
                put(one, "error", failure(e));
            }
            put(one, "ms", SystemClock.elapsedRealtime() - start);
            put(out, server, one);
        }
        return out;
    }

    private static byte[] addressBytes(String dotted) {
        final String[] parts = dotted.split("\\.");
        final byte[] bytes = new byte[4];
        for (int i = 0; i < 4; i++) bytes[i] = (byte) Integer.parseInt(parts[i]);
        return bytes;
    }

    private static byte[] dnsQuery(String name) throws IOException {
        final ByteArrayOutputStream out = new ByteArrayOutputStream();
        out.write(new byte[] {0x4e, 0x53, 0x01, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00});
        for (String label : name.split("\\.")) {
            final byte[] bytes = label.getBytes(StandardCharsets.US_ASCII);
            out.write(bytes.length);
            out.write(bytes);
        }
        out.write(new byte[] {0x00, 0x00, 0x01, 0x00, 0x01});
        return out.toByteArray();
    }

    private static JSONObject tcp() {
        final JSONObject out = new JSONObject();
        final long start = SystemClock.elapsedRealtime();
        try (Socket socket = new Socket()) {
            socket.connect(new InetSocketAddress(InetAddress.getByAddress(addressBytes(TCP_HOST)), 443),
                    TIMEOUT_MS);
            put(out, "connected", socket.isConnected());
            final InetAddress local = socket.getLocalAddress();
            put(out, "local", local == null ? null : local.getHostAddress());
        } catch (Throwable e) {
            put(out, "error", failure(e));
        }
        put(out, "ms", SystemClock.elapsedRealtime() - start);
        return out;
    }

    @SuppressWarnings("deprecation")
    private JSONObject wifi() {
        final JSONObject out = new JSONObject();
        final WifiManager wifi;
        try {
            wifi = (WifiManager) getApplicationContext().getSystemService(Context.WIFI_SERVICE);
        } catch (Throwable e) {
            put(out, "error", failure(e));
            return out;
        }
        put(out, "present", wifi != null);
        if (wifi == null) return out;
        call(out, "enabled", wifi::isWifiEnabled);
        call(out, "state", wifi::getWifiState);
        call(out, "connectionInfo", () -> wifiInfo(wifi.getConnectionInfo()));
        call(out, "dhcpInfo", () -> String.valueOf(wifi.getDhcpInfo()));
        call(out, "scanResults", () -> wifi.getScanResults().size());
        call(out, "configuredNetworks", () -> wifi.getConfiguredNetworks().size());
        call(out, "maxSignalLevel", wifi::getMaxSignalLevel);
        call(out, "signalLevelOfMinus60", () -> wifi.calculateSignalLevel(-60));
        call(out, "is5GHzBandSupported", wifi::is5GHzBandSupported);
        call(out, "isScanAlwaysAvailable", wifi::isScanAlwaysAvailable);
        call(out, "startScan", wifi::startScan);
        call(out, "supportedFeatures", () -> wifi.isP2pSupported() + "/" + wifi.isTdlsSupported());
        return out;
    }

    private interface Call {
        Object run() throws Throwable;
    }

    private static void call(JSONObject out, String name, Call call) {
        try {
            put(out, name, call.run());
        } catch (Throwable e) {
            put(out, name + "Error", failure(e));
        }
    }

    /** The default network's callbacks, each with its time and what it said of the network. */
    private JSONObject watch(int seconds) throws InterruptedException {
        final ConnectivityManager cm = getSystemService(ConnectivityManager.class);
        final JSONArray events = new JSONArray();
        final long start = SystemClock.elapsedRealtime();
        final ConnectivityManager.NetworkCallback callback = new ConnectivityManager.NetworkCallback() {
            private void record(String kind, Network network, NetworkCapabilities nc) {
                final JSONObject event = new JSONObject();
                put(event, "ms", SystemClock.elapsedRealtime() - start);
                put(event, "kind", kind);
                put(event, "network", String.valueOf(network));
                if (nc != null) {
                    put(event, "notMetered", nc.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED));
                    put(event, "validated", nc.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED));
                    put(event, "wifi", nc.hasTransport(NetworkCapabilities.TRANSPORT_WIFI));
                }
                put(event, "activeMetered", cm.isActiveNetworkMetered());
                synchronized (events) {
                    events.put(event);
                }
            }

            @Override
            public void onAvailable(Network network) {
                record("available", network, null);
            }

            @Override
            public void onCapabilitiesChanged(Network network, NetworkCapabilities nc) {
                record("capabilities", network, nc);
            }

            @Override
            public void onLost(Network network) {
                record("lost", network, null);
            }
        };
        cm.registerDefaultNetworkCallback(callback);
        Thread.sleep(seconds * 1000L);
        cm.unregisterNetworkCallback(callback);
        final JSONObject out = new JSONObject();
        put(out, "seconds", seconds);
        synchronized (events) {
            put(out, "events", events);
        }
        return out;
    }
}
