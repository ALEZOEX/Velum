package app.velum;

import com.google.zxing.BarcodeFormat;
import com.google.zxing.ReaderException;
import com.google.zxing.common.BitMatrix;
import com.google.zxing.qrcode.QRCodeWriter;

import java.io.ByteArrayInputStream;
import java.io.IOException;
import java.nio.ByteBuffer;
import java.util.Arrays;

/** Standalone offline checks. Run with the production ZXing JAR. */
public final class QrDecoderTest {
    private static final String LINK = "trojan://synthetic@192.0.2.1:443#lab";
    private static final int SIDE = 320;

    private interface Step { void run() throws Exception; }

    private static void reject(String name, Step step) throws Exception {
        try {
            step.run();
            throw new AssertionError("Unexpected success: " + name);
        } catch (IllegalArgumentException | IOException | ReaderException expected) {
            // Expected rejection.
        }
    }

    private static void draw(int[] pixels, int width, int left, String value) throws Exception {
        BitMatrix code = new QRCodeWriter().encode(value, BarcodeFormat.QR_CODE, SIDE, SIDE);
        for (int y = 0; y < SIDE; y++) {
            for (int x = 0; x < SIDE; x++) {
                pixels[y * width + left + x] = code.get(x, y) ? 0xff000000 : 0xffffffff;
            }
        }
    }

    public static void main(String[] args) throws Exception {
        byte[] source = {1, 2, 3};
        if (!Arrays.equals(QrDecoder.read(new ByteArrayInputStream(source), 3), source)) {
            throw new AssertionError("Changed file bytes");
        }
        for (long size : new long[]{-1, 0, 2, 4, QrDecoder.MAX_BYTES + 1L, Long.MAX_VALUE}) {
            reject("size " + size, () -> QrDecoder.read(new ByteArrayInputStream(source), size));
        }
        reject("invalid width", () -> QrDecoder.sampleSize(-1, 320));
        reject("width over limit", () -> QrDecoder.sampleSize(Integer.MAX_VALUE, 320));
        reject("pixel budget", () -> QrDecoder.sampleSize(4096, 4096));
        if (QrDecoder.sampleSize(1080, 2400) != 2) throw new AssertionError("Wrong sample size");
        int[] single = new int[SIDE * SIDE];
        draw(single, SIDE, 0, LINK);
        if (!LINK.equals(QrDecoder.decode(SIDE, SIDE, single))) throw new AssertionError("Wrong payload");
        int stride = SIDE + 16;
        ByteBuffer y = ByteBuffer.allocateDirect(3 + (SIDE - 1) * stride + SIDE);
        y.position(3);
        for (int i = 0; i < single.length; i++) {
            y.put(3 + (i / SIDE) * stride + (i % SIDE), (byte) single[i]);
        }
        if (!LINK.equals(QrDecoder.camera(SIDE, SIDE, stride, y)) || y.position() != 3) {
            throw new AssertionError("Wrong padded camera frame");
        }
        reject("invalid stride", () -> QrDecoder.camera(SIDE, SIDE, SIDE - 1, y));
        reject("overflow", () -> QrDecoder.camera(SIDE, SIDE, Integer.MAX_VALUE, y));
        y.limit(y.limit() - 1);
        reject("truncated camera frame", () -> QrDecoder.camera(SIDE, SIDE, stride, y));
        Arrays.fill(single, 0xffffffff);
        reject("no code", () -> QrDecoder.decode(SIDE, SIDE, single));
        int[] pair = new int[SIDE * SIDE * 2];
        draw(pair, SIDE * 2, 0, LINK);
        draw(pair, SIDE * 2, SIDE, "https://sub.example.org/feed");
        reject("two codes", () -> QrDecoder.decode(SIDE * 2, SIDE, pair));
        System.out.println("QR decoder checks passed");
    }
}
