// SPDX-License-Identifier: Apache-2.0
package org.example.andarium.netshimprobe;

import android.content.Intent;
import android.net.ConnectivityManager;
import android.net.LinkProperties;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.net.VpnService;
import android.os.ParcelFileDescriptor;
import android.os.SystemClock;
import android.system.Os;
import android.system.OsConstants;
import android.system.StructPollfd;

import org.json.JSONException;
import org.json.JSONObject;

import java.io.FileDescriptor;
import java.net.DatagramPacket;
import java.net.DatagramSocket;
import java.net.InetAddress;
import java.nio.charset.StandardCharsets;

/**
 * The probe's VPN: a tunnel for the probe alone with one route, to TEST-NET-1 (192.0.2.0/24), so
 * no other application's traffic changes. It waits for the framework to report a VPN network,
 * sends a UDP datagram to 192.0.2.1 and reads the tunnel for it: a guest whose own stack routes
 * applications' traffic hands the datagram to the tunnel. It keeps the tunnel, whose name server is
 * 192.0.2.53, a few seconds more, then closes it and adds what it found to vpn.json.
 */
public final class ProbeVpnService extends VpnService {
    static final String EXTRA_FOUND = "found";
    private static final String TUNNEL_ADDRESS = "198.51.100.2";
    private static final String ROUTE = "192.0.2.0";
    private static final String TARGET = "192.0.2.1";
    private static final int PORT = 9;
    private static final byte[] MARKER = "netshim-vpn-probe".getBytes(StandardCharsets.UTF_8);
    private static final int WAIT_MS = 10_000;
    /** The tunnel's name server, which the host learns with the users the tunnel carries (net.dns). */
    private static final String NAME_SERVER = "192.0.2.53";
    /** How long the tunnel stays up after its check, for a host to see it among the VPNs. */
    private static final int HOLD_MS = 3_000;

    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        final String found = intent == null ? null : intent.getStringExtra(EXTRA_FOUND);
        new Thread(() -> {
            JSONObject out;
            try {
                out = found == null ? new JSONObject() : new JSONObject(found);
            } catch (JSONException e) {
                out = new JSONObject();
            }
            run(out);
            ProbeActivity.write(this, "vpn.json", out);
            stopSelf(startId);
        }, "netshim-vpn").start();
        return START_NOT_STICKY;
    }

    private void run(JSONObject out) {
        final ParcelFileDescriptor tunnel;
        try {
            tunnel = new Builder()
                    .setSession("netshim probe")
                    .addAddress(TUNNEL_ADDRESS, 32)
                    .addRoute(ROUTE, 24)
                    .addDnsServer(NAME_SERVER)
                    .addAllowedApplication(getPackageName())
                    .establish();
        } catch (Throwable e) {
            ProbeActivity.put(out, "establishError", ProbeActivity.failure(e));
            return;
        }
        ProbeActivity.put(out, "established", tunnel != null);
        if (tunnel == null) return;
        try {
            final Network network = vpnNetwork();
            ProbeActivity.put(out, "vpnNetwork", network != null);
            if (network != null) {
                final LinkProperties lp =
                        getSystemService(ConnectivityManager.class).getLinkProperties(network);
                ProbeActivity.put(out, "vpnInterface", lp == null ? null : lp.getInterfaceName());
            }
            ProbeActivity.put(out, "tunnelCarried", carried(tunnel.getFileDescriptor(), out));
            SystemClock.sleep(HOLD_MS);
        } finally {
            try {
                tunnel.close();
            } catch (Throwable e) {
                ProbeActivity.put(out, "closeError", ProbeActivity.failure(e));
            }
        }
    }

    /** The VPN network this tunnel brought up, once the framework reports it. */
    private Network vpnNetwork() {
        final ConnectivityManager cm = getSystemService(ConnectivityManager.class);
        final long deadline = SystemClock.elapsedRealtime() + WAIT_MS;
        while (SystemClock.elapsedRealtime() < deadline) {
            for (Network network : cm.getAllNetworks()) {
                final NetworkCapabilities nc = cm.getNetworkCapabilities(network);
                if (nc != null && nc.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) return network;
            }
            SystemClock.sleep(200);
        }
        return null;
    }

    /** Whether a datagram to the tunnel's route comes out of the tunnel. */
    private boolean carried(FileDescriptor fd, JSONObject out) {
        try (DatagramSocket socket = new DatagramSocket()) {
            socket.send(new DatagramPacket(MARKER, MARKER.length, InetAddress.getByName(TARGET), PORT));
        } catch (Throwable e) {
            ProbeActivity.put(out, "sendError", ProbeActivity.failure(e));
            return false;
        }
        final byte[] packet = new byte[2048];
        final long deadline = SystemClock.elapsedRealtime() + WAIT_MS;
        try {
            while (SystemClock.elapsedRealtime() < deadline) {
                final StructPollfd poll = new StructPollfd();
                poll.fd = fd;
                poll.events = (short) OsConstants.POLLIN;
                if (Os.poll(new StructPollfd[] {poll}, 500) <= 0) continue;
                final int length = Os.read(fd, packet, 0, packet.length);
                if (isMarkerDatagram(packet, length)) return true;
            }
        } catch (Throwable e) {
            ProbeActivity.put(out, "readError", ProbeActivity.failure(e));
        }
        return false;
    }

    /** An IPv4 UDP packet to 192.0.2.1 that carries the marker. */
    private static boolean isMarkerDatagram(byte[] packet, int length) {
        if (length < 28 || (packet[0] >> 4 & 0xf) != 4 || packet[9] != OsConstants.IPPROTO_UDP) {
            return false;
        }
        if ((packet[16] & 0xff) != 192 || packet[17] != 0 || (packet[18] & 0xff) != 2 || packet[19] != 1) {
            return false;
        }
        final int header = (packet[0] & 0xf) * 4;
        final String payload = new String(packet, header + 8, Math.max(0, length - header - 8),
                StandardCharsets.UTF_8);
        return payload.contains(new String(MARKER, StandardCharsets.UTF_8));
    }
}
