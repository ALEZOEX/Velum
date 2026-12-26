import 'dart:convert';
import 'dart:ffi';
import 'dart:typed_data';

@Native<Int Function(Pointer<Uint8>, Int, VarArgs<()>)>(symbol: 'open')
external int _open(Pointer<Uint8> path, int flags);

@Native<Int Function(Int, Pointer<Uint8>, Int, Uint32, Pointer<Uint8>)>(
  symbol: 'statx',
)
external int _statx(
  int fd,
  Pointer<Uint8> path,
  int flags,
  int mask,
  Pointer<Uint8> result,
);

@Native<IntPtr Function(Int, Pointer<Uint8>, Size)>(symbol: 'read')
external int _read(int fd, Pointer<Uint8> buffer, int length);

@Native<Int Function(Int)>(symbol: 'close')
external int _close(int fd);

@Native<Pointer<Uint8> Function(Size)>(symbol: 'malloc')
external Pointer<Uint8> _malloc(int size);

@Native<Void Function(Pointer<Uint8>)>(symbol: 'free')
external void _free(Pointer<Uint8> buffer);

const _invalid = FormatException();

/// Run off the UI isolate. O_NONBLOCK prevents waiting for a FIFO writer,
/// but regular file I/O can still block (e.g. on a network mount).
Uint8List readLinuxQrFile(String path, {void Function()? afterOpen}) {
  if (path.contains('\x00')) throw _invalid;
  // Linux UAPI O_NOFOLLOW differs between Flutter desktop targets. Follow
  // directory aliases as usual, but never a link at the selected filename.
  final noFollow = switch (Abi.current()) {
    Abi.linuxX64 => 0x20000,
    Abi.linuxArm64 => 0x8000,
    _ => throw _invalid,
  };
  const nonBlock = 0x800, closeOnExec = 0x80000, noCtty = 0x100;
  final name = utf8.encode(path);
  final fd = _withBuffer(name.length + 1, (buffer) {
    buffer.asTypedList(name.length).setAll(0, name);
    buffer[name.length] = 0;
    return _open(buffer, noFollow | nonBlock | closeOnExec | noCtty);
  });
  if (fd < 0) throw _invalid;
  try {
    afterOpen?.call();
    final size = _regularFileSize(fd);
    if (size < 33 || size > 16 * 1024 * 1024) throw _invalid;
    return _withBuffer(size + 1, (data) {
      var offset = 0;
      while (offset < size) {
        final count = _read(fd, data + offset, size - offset);
        if (count <= 0) throw _invalid;
        offset += count;
      }
      if (_read(fd, data + size, 1) != 0) throw _invalid;
      return Uint8List.fromList(data.asTypedList(size));
    });
  } finally {
    _close(fd);
  }
}

T _withBuffer<T>(int size, T Function(Pointer<Uint8>) use) {
  final buffer = _malloc(size);
  if (buffer == nullptr) throw _invalid;
  try {
    return use(buffer);
  } finally {
    _free(buffer);
  }
}

int _regularFileSize(int fd) {
  // Unlike struct stat, the Linux statx layout is common to both ABIs.
  const atEmptyPath = 0x1000, statxTypeAndSize = 0x201;
  const fileType = 0xf000, regular = 0x8000;
  return _withBuffer(257, (result) {
    final emptyPath = result + 256;
    emptyPath.value = 0;
    if (_statx(fd, emptyPath, atEmptyPath, statxTypeAndSize, result) != 0) {
      throw _invalid;
    }
    final fields = ByteData.sublistView(result.asTypedList(256));
    final mask = fields.getUint32(0, Endian.host);
    final mode = fields.getUint16(28, Endian.host);
    if (mask & statxTypeAndSize != statxTypeAndSize ||
        mode & fileType != regular) {
      throw _invalid;
    }
    return fields.getUint64(40, Endian.host);
  });
}
