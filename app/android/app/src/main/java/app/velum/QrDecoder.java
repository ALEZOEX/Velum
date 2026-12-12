package app.velum;

import com.google.zxing.BinaryBitmap;
import com.google.zxing.DecodeHintType;
import com.google.zxing.PlanarYUVLuminanceSource;
import com.google.zxing.RGBLuminanceSource;
import com.google.zxing.ReaderException;
import com.google.zxing.ResultPointCallback;
import com.google.zxing.common.DecoderResult;
import com.google.zxing.common.DetectorResult;
import com.google.zxing.common.HybridBinarizer;
import com.google.zxing.multi.qrcode.detector.MultiDetector;
import com.google.zxing.qrcode.decoder.Decoder;

import java.io.IOException;
import java.io.InputStream;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.util.EnumMap;
import java.util.Map;

/** Bounded, local QR decoding. No Android context, URLs, credentials or file paths. */
final class QrDecoder {
    static final int MAX_BYTES = 8 * 1024 * 1024;
    private static final int MAX_PIXELS = 2 * 1024 * 1024;

    private QrDecoder() {}

    static byte[] read(InputStream stream, long length) throws IOException {
        if (length <= 0 || length > MAX_BYTES) throw new IOException();
        byte[] bytes = new byte[(int) length];
        int offset = 0;
        while (offset < bytes.length) {
            int read = stream.read(bytes, offset, bytes.length - offset);
            if (read <= 0) throw new IOException();
            offset += read;
        }
        if (stream.read() != -1) throw new IOException();
        return bytes;
    }

    // Reject oversized dimensions before BitmapFactory allocates any pixels.
    static int sampleSize(int width, int height) {
        if (width < 21 || height < 21 || width > 4096 || height > 4096 ||
                (long) width * height > 8 * 1024 * 1024) throw new IllegalArgumentException();
        int sample = 1;
        while (((width + sample - 1) / sample) * ((height + sample - 1) / sample) > MAX_PIXELS) {
            sample *= 2;
        }
        return sample;
    }

    static String decode(int width, int height, int[] pixels) throws ReaderException {
        if (sampleSize(width, height) != 1 || pixels.length != width * height) {
            throw new IllegalArgumentException();
        }
        // ZXing ignores alpha. Avoid reading a code hidden in invisible pixels.
        for (int i = 0; i < pixels.length; i++) {
            if ((pixels[i] >>> 24) < 128) pixels[i] = 0xffffffff;
        }
        return readCode(new BinaryBitmap(new HybridBinarizer(
                new RGBLuminanceSource(width, height, pixels))));
    }

    // Camera2 YUV_420_888 has one byte per luma sample. Do not copy padding
    // or assume the final scanline includes the unused part of its stride.
    static String camera(int width, int height, int stride, ByteBuffer source) throws ReaderException {
        if (sampleSize(width, height) != 1 || stride < width ||
                (long) stride * (height - 1) + width > source.remaining()) {
            throw new IllegalArgumentException();
        }
        byte[] frame = new byte[width * height];
        ByteBuffer view = source.duplicate();
        for (int row = 0; row < height; row++) {
            view.position(source.position() + row * stride);
            view.get(frame, row * width, width);
        }
        return readCode(new BinaryBitmap(new HybridBinarizer(new PlanarYUVLuminanceSource(
                frame, width, height, 0, 0, width, height, false))));
    }

    private static String readCode(BinaryBitmap image) throws ReaderException {
        Map<DecodeHintType, Object> hints = new EnumMap<>(DecodeHintType.class);
        hints.put(DecodeHintType.CHARACTER_SET, "UTF-8");
        hints.put(DecodeHintType.TRY_HARDER, Boolean.TRUE);
        // Limit the number of finder patterns before ZXing groups them in triples.
        int[] points = {0};
        hints.put(DecodeHintType.NEED_RESULT_POINT_CALLBACK, (ResultPointCallback) point -> {
            if (++points[0] > 24) throw new IllegalArgumentException();
        });
        DetectorResult[] found = new MultiDetector(image.getBlackMatrix()).detectMulti(hints);
        if (found.length != 1) throw new IllegalArgumentException();
        DecoderResult result = new Decoder().decode(found[0].getBits(), hints);
        String text = result.getText();
        if (result.hasStructuredAppend() || text == null || text.isEmpty() ||
                text.getBytes(StandardCharsets.UTF_8).length > 2953 || text.indexOf('\ufffd') >= 0) {
            throw new IllegalArgumentException();
        }
        return text;
    }
}
