import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

const _bmpHeaderSize = 14;
const _maxImageBytes = 64 * 1024 * 1024;
final _deflate = ZLibCodec(raw: true);

Uint8List? encodeClipboardBmp(Uint8List bmp) {
  if (bmp.length < _bmpHeaderSize + 40 ||
      bmp.length > _maxImageBytes ||
      bmp[0] != 0x42 ||
      bmp[1] != 0x4d) {
    return null;
  }
  return Uint8List.fromList(
    _deflate.encode(Uint8List.sublistView(bmp, _bmpHeaderSize)),
  );
}

Uint8List? decodeClipboardBmp(Uint8List payload) {
  final sink = _BoundedImageSink();
  try {
    final decoder = _deflate.decoder.startChunkedConversion(sink);
    decoder.add(payload);
    decoder.close();
    final dib = sink.bytes.takeBytes();
    if (dib.length < 40) return null;
    final view = ByteData.sublistView(dib);
    final header = view.getUint32(0, Endian.little);
    final width = view.getInt32(4, Endian.little);
    final height = view.getInt32(8, Endian.little).abs();
    final depth = view.getUint16(14, Endian.little);
    final compression = view.getUint32(16, Endian.little);
    if (![40, 52, 56, 108, 124].contains(header) ||
        header >= dib.length ||
        width <= 0 ||
        height <= 0 ||
        width * height > _maxImageBytes ~/ 4 ||
        ![1, 4, 8, 16, 24, 32].contains(depth) ||
        ![0, 3, 6].contains(compression)) {
      return null;
    }
    final palette = view.getUint32(32, Endian.little);
    if (palette > 256) return null;
    final offset =
        header +
        (palette == 0 && depth <= 8 ? 1 << depth : palette) * 4 +
        (header == 40 && compression != 0 ? (compression == 6 ? 16 : 12) : 0);
    final rowBytes = ((width * depth + 31) ~/ 32) * 4;
    if (offset + rowBytes * height > dib.length) return null;
    final bmp = Uint8List(_bmpHeaderSize + dib.length);
    final output = ByteData.sublistView(bmp);
    bmp[0] = 0x42;
    bmp[1] = 0x4d;
    output.setUint32(2, bmp.length, Endian.little);
    output.setUint32(10, _bmpHeaderSize + offset, Endian.little);
    bmp.setAll(_bmpHeaderSize, dib);
    return bmp;
  } on FormatException {
    return null;
  }
}

class _BoundedImageSink extends ByteConversionSink {
  final bytes = BytesBuilder();

  @override
  void add(List<int> chunk) {
    if (bytes.length + chunk.length > _maxImageBytes) {
      throw const FormatException('Clipboard image too large');
    }
    bytes.add(chunk);
  }

  @override
  void close() {}
}
