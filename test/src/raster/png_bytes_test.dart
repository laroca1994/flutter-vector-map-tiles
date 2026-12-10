import 'dart:typed_data';
import 'dart:ui';

import 'package:test/test.dart';
import 'package:vector_map_tiles/src/raster/png_bytes.dart';

/// Colours of every kind, and pixels half and nearly transparent.
Future<Image> _varied(int side) {
  final recorder = PictureRecorder();
  final canvas = Canvas(recorder);
  final s = side.toDouble();
  canvas.drawRect(
      Rect.fromLTWH(0, 0, s, s),
      Paint()
        ..shader = Gradient.linear(
            Offset.zero,
            Offset(s, s),
            const [Color(0xFFFF0000), Color(0xFF00FF00), Color(0xFF0000FF)],
            const [0, 0.5, 1]));
  canvas.drawCircle(
      Offset(s / 2, s / 2), s / 3, Paint()..color = const Color(0x80FFFFFF));
  canvas.drawRect(
      Rect.fromLTWH(0, 0, s / 4, s), Paint()..color = const Color(0x08102030));
  canvas.drawLine(
      Offset.zero,
      Offset(s, s / 2),
      Paint()
        ..color = const Color(0xC0FFAA00)
        ..strokeWidth = 3);
  return recorder.endRecording().toImage(side, side);
}

Future<Uint8List> _pixels(Image image) async =>
    (await image.toByteData(format: ImageByteFormat.rawStraightRgba))!
        .buffer
        .asUint8List();

Future<void> _roundTrip(Image image) async {
  final rgba = await _pixels(image);
  final png = pngFromRgba(rgba, image.width, image.height);
  final codec = await instantiateImageCodec(png);
  final decoded = (await codec.getNextFrame()).image;

  expect(decoded.width, image.width);
  expect(decoded.height, image.height);
  expect(await _pixels(decoded), rgba);
}

void main() {
  test('a 256 px tile comes back from its PNG byte for byte', () async {
    await _roundTrip(await _varied(256));
  });

  test('a 512 px tile comes back from its PNG byte for byte', () async {
    await _roundTrip(await _varied(512));
  });

  test('a single half transparent pixel comes back from its PNG', () async {
    final recorder = PictureRecorder();
    Canvas(recorder).drawRect(const Rect.fromLTWH(0, 0, 1, 1),
        Paint()..color = const Color(0x80C81E0A));
    await _roundTrip(await recorder.endRecording().toImage(1, 1));
  });

  test('opaque pixels written by hand come back exactly', () async {
    // Semi-transparent ones the engine decodes premultiplied, so a value
    // that no drawn pixel could have may come back off by one.
    final rgba = Uint8List.fromList([
      for (var i = 0; i < 3 * 2; i++) ...[i * 40, 255 - i * 30, 7 * i, 255]
    ]);
    final decoded =
        (await (await instantiateImageCodec(pngFromRgba(rgba, 3, 2)))
                .getNextFrame())
            .image;

    expect(await _pixels(decoded), rgba);
  });

  test('the job encodes the same as the function', () {
    final rgba = Uint8List.fromList(List.generate(2 * 3 * 4, (i) => i * 7));
    final job = pngJob(RgbaImage.fromBytes(rgba, 2, 3));

    expect(job.computeFunction(job.value), pngFromRgba(rgba, 2, 3));
  });

  test('encodePng gives the same bytes as pngFromRgba', () {
    final rgba = Uint8List.fromList(List.generate(4 * 2 * 4, (i) => i * 5));

    expect(encodePng(RgbaImage.fromBytes(rgba, 4, 2)), pngFromRgba(rgba, 4, 2));
  });
}
