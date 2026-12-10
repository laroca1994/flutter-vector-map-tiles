import 'dart:typed_data';
import 'dart:ui';

import 'package:executor_lib/executor_lib.dart';
import 'package:test/test.dart';
import 'package:vector_map_tiles/src/cache/byte_storage.dart';
import 'package:vector_map_tiles/src/cache/storage_cache.dart';
import 'package:vector_map_tiles/src/raster/storage_image_cache.dart';
import 'package:vector_map_tiles/vector_map_tiles.dart';
import 'package:vector_tile_renderer/vector_tile_renderer.dart';

class _MemoryStorage implements ByteStorage {
  final files = <String, Uint8List>{};

  @override
  Future<void> write(String path, Uint8List bytes) async => files[path] = bytes;

  @override
  Future<Uint8List?> read(String path) async => files[path];

  @override
  Future<void> delete(String path) async => files.remove(path);

  @override
  Future<bool> exists(String key) async => files.containsKey(key);

  @override
  Future<List<ByteStorageEntry>> list() async => [];
}

Future<Image> _square(int side) {
  final recorder = PictureRecorder();
  final canvas = Canvas(recorder);
  canvas.drawRect(Rect.fromLTWH(0, 0, side.toDouble(), side.toDouble()),
      Paint()..color = const Color(0xFF336699));
  canvas.drawCircle(Offset(side / 3, side / 2), side / 4,
      Paint()..color = const Color(0x80E0A030));
  return recorder.endRecording().toImage(side, side);
}

Future<Uint8List> _pixels(Image image) async =>
    (await image.toByteData(format: ImageByteFormat.rawStraightRgba))!
        .buffer
        .asUint8List();

class _DroppingExecutor extends ImmediateExecutor {
  @override
  Future<R> submit<Q, R>(Job<Q, R> job) =>
      Future.error(CancellationException());
}

void main() {
  final tile = TileIdentity(14, 5500, 9800);
  late _MemoryStorage storage;
  late StorageImageCache cache;

  setUp(() {
    storage = _MemoryStorage();
    cache = StorageImageCache(
        ProvidedThemes.lightTheme(),
        StorageCache(storage, const Duration(days: 1), 1 << 30),
        ImmediateExecutor());
  });

  test('a tile stored soft is found when it is asked for soft', () async {
    await cache.put(tile, await _square(256), 3, true);

    final soft = await cache.retrieve(tile, 3, 256);
    expect(soft?.width, 256);
    // Another label step is another image.
    expect(await cache.retrieve(tile, 2, 256), isNull);
  });

  test('a tile stored soft never stands in for the sharp one', () async {
    await cache.put(tile, await _square(256), 0, true);

    expect(await cache.retrieve(tile), isNull);
  });

  test('a tile stored sharp still serves a soft request', () async {
    await cache.put(tile, await _square(512));

    expect((await cache.retrieve(tile))?.width, 512);
    expect((await cache.retrieve(tile, 0, 256))?.width, 256);
    expect(storage.files.keys.single.contains('soft'), isFalse);
  });

  test('what is stored comes back the same, soft and sharp', () async {
    final sharp = await _square(512);
    final soft = await _square(256);
    await cache.put(tile, sharp);
    await cache.put(tile, soft, 0, true);

    expect(await _pixels((await cache.retrieve(tile))!), await _pixels(sharp));
    expect(await _pixels((await cache.retrieve(tile, 0, 256))!),
        await _pixels(soft));
  });

  test('a dropped encoding stores nothing and does not throw', () async {
    final dropping = StorageImageCache(
        ProvidedThemes.lightTheme(),
        StorageCache(storage, const Duration(days: 1), 1 << 30),
        _DroppingExecutor());

    expect(await dropping.encode(await _square(256)), isNull);
    await dropping.put(tile, await _square(256));
    expect(storage.files, isEmpty);
  });
}
