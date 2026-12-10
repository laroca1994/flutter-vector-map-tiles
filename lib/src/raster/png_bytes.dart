import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:executor_lib/executor_lib.dart';

/// How hard the zlib stream of a stored tile is squeezed. A stored tile is
/// only a cache: level 1 is several times faster than the default 6 and the
/// file comes out a little larger, which the storage limit absorbs.
const pngZlibLevel = 1;

/// The raw pixels of a drawn tile, to encode as a PNG on an isolate.
class RgbaImage {
  /// Handed over to the isolate without copying it again.
  final TransferableTypedData pixels;
  final int width;
  final int height;

  RgbaImage(this.pixels, this.width, this.height);

  RgbaImage.fromBytes(Uint8List rgba, this.width, this.height)
      : pixels = TransferableTypedData.fromList([rgba]);
}

/// The [Job] that encodes [image] as a PNG, off the UI isolate.
Job<RgbaImage, Uint8List> pngJob(RgbaImage image) =>
    Job('png ${image.width}x${image.height}', encodePng, image,
        deduplicationKey: null);

/// Top level, so that it can run on an isolate. See [pngFromRgba].
Uint8List encodePng(RgbaImage image) => pngFromRgba(
    image.pixels.materialize().asUint8List(), image.width, image.height);

/// [rgba] (straight, not premultiplied: `ImageByteFormat.rawStraightRgba`)
/// as an 8-bit RGBA PNG: no filter on any row and a single IDAT chunk. The
/// engine's own encoder took 40–90 ms a tile on the UI thread of a low-end
/// phone, and could not run on an isolate.
Uint8List pngFromRgba(Uint8List rgba, int width, int height) {
  final rowBytes = width * 4;
  if (rgba.length != rowBytes * height) {
    throw ArgumentError(
        '${rgba.length} bytes are not $width x $height RGBA pixels');
  }
  // Each row is the filter type (0, none) followed by its pixels.
  final raw = Uint8List((rowBytes + 1) * height);
  for (var y = 0; y < height; y++) {
    raw.setRange(
        y * (rowBytes + 1) + 1, (y + 1) * (rowBytes + 1), rgba, y * rowBytes);
  }
  final compressed = ZLibEncoder(level: pngZlibLevel).convert(raw);

  final header = ByteData(13)
    ..setUint32(0, width)
    ..setUint32(4, height)
    ..setUint8(8, 8) // bit depth
    ..setUint8(9, 6) // color type: RGBA
    ..setUint8(10, 0) // compression: deflate
    ..setUint8(11, 0) // filter method
    ..setUint8(12, 0); // no interlace

  final out = BytesBuilder(copy: false)
    ..add(const [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]);
  _chunk(out, 'IHDR', header.buffer.asUint8List());
  _chunk(out, 'IDAT', compressed);
  _chunk(out, 'IEND', const []);
  return out.takeBytes();
}

void _chunk(BytesBuilder out, String type, List<int> data) {
  final typeBytes = type.codeUnits;
  final length = ByteData(4)..setUint32(0, data.length);
  out.add(length.buffer.asUint8List());
  out.add(typeBytes);
  out.add(data);
  var crc = _crcUpdate(0xFFFFFFFF, typeBytes);
  crc = _crcUpdate(crc, data) ^ 0xFFFFFFFF;
  final crcBytes = ByteData(4)..setUint32(0, crc);
  out.add(crcBytes.buffer.asUint8List());
}

int _crcUpdate(int crc, List<int> bytes) {
  final table = _crcTable;
  for (final byte in bytes) {
    crc = table[(crc ^ byte) & 0xFF] ^ (crc >> 8);
  }
  return crc;
}

final Uint32List _crcTable = () {
  final table = Uint32List(256);
  for (var n = 0; n < 256; n++) {
    var c = n;
    for (var k = 0; k < 8; k++) {
      c = (c & 1) != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1;
    }
    table[n] = c;
  }
  return table;
}();
