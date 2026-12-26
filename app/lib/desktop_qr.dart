import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/services.dart' show MethodChannel;
import 'package:zxing_lib/common.dart';
import 'package:zxing_lib/multi.dart';
import 'package:zxing_lib/qrcode.dart' show Decoder;
import 'package:zxing_lib/zxing.dart';

const _invalid = FormatException('Неверное изображение QR-кода.');
const _windowsError = FormatException(
  'Выберите локальный PNG до 8 МБ с одним QR-кодом.',
);
const _linuxError = FormatException(
  'Выберите PNG, JPEG или WebP до 16 МБ с одним QR-кодом.',
);
FormatException get desktopQrError =>
    Platform.isWindows ? _windowsError : _linuxError;
const _timeout = Duration(seconds: 10);

// The file picker filter is only a hint. Check the actual file and read
// through the same handle used to measure it, with a hard allocation limit.
Future<String> readDesktopQr(String path) async {
  try {
    final bytes = await _readImage(path).timeout(_timeout);
    final pixels = await _loadPixels(bytes).timeout(_timeout);
    return await _scan(pixels);
  } catch (_) {
    // File and decoder errors may contain the path or part of the payload.
    throw desktopQrError;
  }
}

Future<Uint8List> _readImage(String path) async {
  final lower = path.toLowerCase();
  final png = lower.endsWith('.png');
  final jpeg = lower.endsWith('.jpg') || lower.endsWith('.jpeg');
  final webp = lower.endsWith('.webp');
  if (Platform.isWindows) {
    if (!png) throw _invalid;
    final bytes = await const MethodChannel('velum/window')
        .invokeMethod<Uint8List>('readLocalQrFile', path);
    if (bytes == null || bytes.length < 33 || bytes.length > 8 * 1024 * 1024) {
      throw _invalid;
    }
    _checkPng(bytes, ByteData.sublistView(bytes));
    return bytes;
  } else if (!Platform.isLinux || !(png || jpeg || webp)) {
    throw _invalid;
  }
  if (await FileSystemEntity.type(path, followLinks: false) !=
      FileSystemEntityType.file) {
    throw _invalid;
  }
  const maxBytes = 16 * 1024 * 1024;
  final file = await File(path).open();
  try {
    final length = await file.length();
    if (length < 33 || length > maxBytes) throw _invalid;
    final bytes = await file.read(length);
    if (bytes.length != length || await file.readByte() != -1) throw _invalid;
    final header = ByteData.sublistView(bytes);
    if (png) {
      _checkPng(bytes, header);
    } else if (jpeg) {
      if (header.getUint32(0) >> 8 != 0xffd8ff ||
          header.getUint16(length - 2) != 0xffd9) {
        throw _invalid;
      }
    } else if (header.getUint32(0) != 0x52494646 || // RIFF
        header.getUint32(4, Endian.little) != length - 8 ||
        header.getUint32(8) != 0x57454250) {
      // WEBP
      throw _invalid;
    }
    return bytes;
  } finally {
    await file.close();
  }
}

typedef _Pixels = ({int width, int height, Uint8List rgba});

void _checkPng(Uint8List png, ByteData header) {
  if (header.getUint32(0) != 0x89504e47 ||
      header.getUint32(4) != 0x0d0a1a0a ||
      header.getUint32(8) != 13 ||
      header.getUint32(12) != 0x49484452) {
    throw _invalid;
  }
  _checkDimensions(header.getUint32(16), header.getUint32(20));

  // Reject animations even on platforms whose PNG decoder only exposes
  // the default frame, and reject trailing data after IEND.
  var pos = 33;
  while (true) {
    if (pos + 12 > png.length) throw _invalid;
    final size = header.getUint32(pos);
    final tag = header.getUint32(pos + 4);
    pos += 12 + size;
    if (tag == 0x6163544c || tag == 0x49484452) throw _invalid; // acTL, IHDR
    if (tag == 0x49454e44) {
      // IEND
      if (size != 0 || pos != png.length) throw _invalid;
      break;
    }
  }
}

void _checkDimensions(int width, int height) {
  if (width < 21 ||
      height < 21 ||
      width > 4096 ||
      height > 4096 ||
      width * height > 8 * 1024 * 1024) {
    throw _invalid;
  }
}

Future<_Pixels> _loadPixels(Uint8List bytes) async {
  final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
  ui.ImageDescriptor? descriptor;
  ui.Codec? codec;
  try {
    // Check intrinsic dimensions before requesting any decoded frame.
    descriptor = await ui.ImageDescriptor.encoded(buffer);
    final width = descriptor.width;
    final height = descriptor.height;
    _checkDimensions(width, height);
    final scale = width * height > 2 * 1024 * 1024 ? 2 : 1;
    codec = await descriptor.instantiateCodec(
      targetWidth: width ~/ scale,
      targetHeight: height ~/ scale,
    );
    if (codec.frameCount != 1) throw _invalid;
    final image = (await codec.getNextFrame()).image;
    try {
      final rgba = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
      if (rgba == null) throw _invalid;
      return (
        width: image.width,
        height: image.height,
        rgba: Uint8List.sublistView(rgba),
      );
    } finally {
      image.dispose();
    }
  } finally {
    codec?.dispose();
    descriptor?.dispose();
    buffer.dispose();
  }
}

class _PointLimit implements ResultPointCallback {
  int count = 0;
  @override
  void foundPossibleResultPoint(ResultPoint point) {
    // MultiDetector groups candidate finder patterns into triples.
    if (++count > 24) throw _invalid;
  }
}

Future<String> _scan(_Pixels pixels) async {
  final port = ReceivePort();
  Isolate? worker;
  try {
    worker = await Isolate.spawn(
      _decode,
      (port.sendPort, pixels),
      onExit: port.sendPort,
      onError: port.sendPort,
    );
    final result = await port.first.timeout(_timeout);
    if (result is! String || result.isEmpty) throw _invalid;
    return result;
  } finally {
    worker?.kill(priority: Isolate.immediate);
    port.close();
  }
}

void _decode((SendPort, _Pixels) input) {
  final (reply, pixels) = input;
  try {
    final rgba = pixels.rgba;
    final gray = Uint8List(pixels.width * pixels.height);
    for (var i = 0; i < gray.length; i++) {
      final offset = i * 4;
      // rawRgba is premultiplied. Composite on white, ignoring hidden ink.
      final alpha = rgba[offset + 3];
      final luminance = RGBLuminanceSource.getLuminance(
        rgba[offset],
        rgba[offset + 1],
        rgba[offset + 2],
      );
      gray[i] = alpha < 128 ? 255 : 255 - alpha + luminance;
    }
    final source = RGBLuminanceSource.orig(pixels.width, pixels.height, gray);
    final matrix = HybridBinarizer(source).blackMatrix;
    final hints = DecodeHint(
      characterSet: 'UTF-8',
      tryHarder: true,
      needResultPointCallback: _PointLimit(),
    );
    final codes = MultiDetector(matrix).detectMulti(hints);
    if (codes.length != 1) throw _invalid;
    final result = Decoder().decodeMatrix(codes.single.bits, hints);
    if (result.hasStructuredAppend) throw _invalid;
    reply.send(result.text);
  } catch (_) {
    reply.send(null);
  }
}
