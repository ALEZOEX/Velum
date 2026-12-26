package app.velum.scopelab;

import java.io.IOException;
import java.io.InputStream;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.net.Proxy;
import java.net.Socket;
import java.net.SocketException;
import java.net.SocketTimeoutException;
import java.nio.charset.StandardCharsets;
import java.util.concurrent.TimeUnit;

/** Only the two documentation addresses implemented by scripts/test-android-peer.py. */
final class FixtureHttp {
    // 198.51.100.10 and 2001:db8::10. No resolver, proxy, redirect or configurable URL.
    private static final byte[] IPV4 = {(byte) 198, 51, 100, 10};
    private static final byte[] IPV6 = {0x20, 1, 0x0d, (byte) 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x10};
    private static final int TIMEOUT = 4000;

    static String check(boolean ipv6, String expected) {
        long deadline = System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(TIMEOUT);
        try (Socket socket = new Socket(Proxy.NO_PROXY)) {
            InetAddress address = InetAddress.getByAddress(ipv6 ? IPV6 : IPV4);
            // A failed connect may discard the socket. Capture the ephemeral port first.
            socket.bind(null);
            int port = socket.getLocalPort();
            try {
                socket.connect(new InetSocketAddress(address, 18080), TIMEOUT);
            } catch (SocketException | SocketTimeoutException unreachable) {
                return "NO_CONNECT:" + port;
            }
            socket.getOutputStream().write(
                "GET / HTTP/1.1\r\nHost: velum.test\r\nConnection: close\r\n\r\n"
                    .getBytes(StandardCharsets.US_ASCII));
            InputStream input = socket.getInputStream();
            byte[] data = new byte[1024];
            int length = 0;
            while (length < data.length) {
                int left = (int) TimeUnit.NANOSECONDS.toMillis(deadline - System.nanoTime());
                if (left <= 0) return "TIMEOUT";
                socket.setSoTimeout(left);
                int n = input.read(data, length, data.length - length);
                if (n == -1) {
                    String reply = new String(data, 0, length, StandardCharsets.US_ASCII);
                    return valid(reply, expected) ? "OK:" + port : "BAD_REPLY";
                }
                length += n;
            }
            return "BAD_REPLY";
        } catch (SocketTimeoutException timeout) {
            return "TIMEOUT";
        } catch (IOException | SecurityException error) {
            return "IO_ERROR";
        }
    }

    static boolean valid(String reply, String expected) {
        int end = reply.indexOf("\r\n\r\n");
        if (end < 0 || !reply.substring(end + 4).equals(expected)) return false;
        String[] headers = reply.substring(0, end).split("\r\n");
        if (!headers[0].matches("HTTP/1\\.[01] 200 OK")) return false;
        boolean lengthSeen = false;
        for (int i = 1; i < headers.length; i++) {
            int colon = headers[i].indexOf(':');
            if (colon < 1) return false;
            String name = headers[i].substring(0, colon);
            if ("Transfer-Encoding".equalsIgnoreCase(name)) return false;
            if ("Content-Length".equalsIgnoreCase(name)) {
                if (lengthSeen || !headers[i].substring(colon + 1).trim().equals(
                        Integer.toString(expected.length()))) return false;
                lengthSeen = true;
            }
        }
        return lengthSeen;
    }
}
