import 'dart:typed_data';
import 'dart:ui';

import 'package:executor_lib/executor_lib.dart';
import 'package:latlong2/latlong.dart';
import 'package:test/test.dart';
import 'package:vector_map_tiles/src/cache/byte_storage.dart';
import 'package:vector_map_tiles/src/cache/image_loading_cache.dart';
import 'package:vector_map_tiles/src/cache/storage_cache.dart';
import 'package:vector_map_tiles/src/raster/storage_image_cache.dart';
import 'package:vector_map_tiles/src/raster/tile_loader.dart';
import 'package:vector_map_tiles/src/raster/tile_priority.dart';
import 'package:vector_map_tiles/src/stream/tile_supplier.dart';
import 'package:vector_map_tiles/src/stream/tile_supplier_raster.dart';
import 'package:vector_map_tiles/vector_map_tiles.dart';
import 'package:vector_tile_renderer/vector_tile_renderer.dart';

/// Each write takes a while, and it counts how many are going on at once.
class _SlowStorage implements ByteStorage {
  final files = <String, Uint8List>{};
  var writing = 0;
  var mostWriting = 0;

  @override
  Future<void> write(String path, Uint8List bytes) async {
    writing++;
    if (writing > mostWriting) mostWriting = writing;
    await Future.delayed(const Duration(milliseconds: 20));
    files[path] = bytes;
    writing--;
  }

  @override
  Future<Uint8List?> read(String path) async => files[path];

  @override
  Future<void> delete(String path) async => files.remove(path);

  @override
  Future<bool> exists(String key) async => files.containsKey(key);

  @override
  Future<List<ByteStorageEntry>> list() async => [];
}

class _NoTiles implements TileProvider {
  @override
  int get maximumZoom => 14;

  @override
  Future<TileResponse> provide(TileRequest request) =>
      throw UnimplementedError();

  @override
  Future<TileResponse> provideLocalCopy(TileRequest request) =>
      throw UnimplementedError();
}

class _DroppingExecutor extends ImmediateExecutor {
  @override
  Future<R> submit<Q, R>(Job<Q, R> job) =>
      Future.error(CancellationException());
}

Future<Image> _square(int side) {
  final recorder = PictureRecorder();
  Canvas(recorder).drawRect(
      Rect.fromLTWH(0, 0, side.toDouble(), side.toDouble()),
      Paint()..color = const Color(0xFF336699));
  return recorder.endRecording().toImage(side, side);
}

TileLoader _loader(StorageCache storage, Executor executor) {
  final theme = ProvidedThemes.lightTheme();
  return TileLoader(
      theme,
      null,
      null,
      _NoTiles(),
      RasterTileProvider(
          providers: const TileProviders({}),
          cache: ImageLoadingCache(
              delegate: storage, providers: const TileProviders({}))),
      TileOffset.DEFAULT,
      StorageImageCache(theme, storage, executor),
      2);
}

Future<void> _untilIdle(TileLoader loader) async {
  while (!loader.storesIdle) {
    await Future.delayed(const Duration(milliseconds: 5));
  }
}

void main() {
  test('tiles handed over at once are all stored, six at a time at most',
      () async {
    final storage = _SlowStorage();
    final loader = _loader(
        StorageCache(storage, const Duration(days: 1), 1 << 30),
        ImmediateExecutor());

    final image = await _square(256);
    for (var x = 0; x < 20; x++) {
      loader.storeLater(TileIdentity(14, x, 9800), image, 0, soft: x.isOdd);
    }
    await _untilIdle(loader);

    expect(storage.files, hasLength(20));
    expect(storage.mostWriting, greaterThan(1));
    expect(storage.mostWriting, lessThanOrEqualTo(6));
  });

  test('while tiles are being drawn, one is stored at a time', () async {
    final storage = _SlowStorage();
    final loader = _loader(
        StorageCache(storage, const Duration(days: 1), 1 << 30),
        ImmediateExecutor());
    loader.drawingForTest = () => true;

    final image = await _square(256);
    for (var x = 0; x < 12; x++) {
      loader.storeLater(TileIdentity(14, x, 9800), image, 0);
    }
    await _untilIdle(loader);

    expect(storage.files, hasLength(12));
    expect(storage.mostWriting, 1);
  });

  test('once the map is quiet the waiting ones are stored several at a time',
      () async {
    final storage = _SlowStorage();
    final loader = _loader(
        StorageCache(storage, const Duration(days: 1), 1 << 30),
        ImmediateExecutor());
    var drawing = true;
    loader.drawingForTest = () => drawing;

    final image = await _square(256);
    for (var x = 0; x < 20; x++) {
      loader.storeLater(TileIdentity(14, x, 9800), image, 0);
    }
    await Future.delayed(const Duration(milliseconds: 60));
    drawing = false;
    await _untilIdle(loader);

    expect(storage.files, hasLength(20));
    expect(storage.mostWriting, greaterThan(1));
    expect(storage.mostWriting, lessThanOrEqualTo(6));
  });

  test('drawing again brings it back to one at a time', () async {
    final storage = _SlowStorage();
    final loader = _loader(
        StorageCache(storage, const Duration(days: 1), 1 << 30),
        ImmediateExecutor());
    var drawing = false;
    loader.drawingForTest = () => drawing;

    final image = await _square(256);
    for (var x = 0; x < 60; x++) {
      loader.storeLater(TileIdentity(14, x, 9800), image, 0);
    }
    await Future.delayed(const Duration(milliseconds: 30));
    drawing = true;
    // Let the loops that are one too many retire.
    await Future.delayed(const Duration(milliseconds: 80));
    expect(storage.mostWriting, greaterThan(1));
    storage.mostWriting = 0;
    await _untilIdle(loader);

    expect(storage.files, hasLength(60));
    expect(storage.mostWriting, 1);
  });

  test('with the camera moving, one is stored at a time', () async {
    final storage = _SlowStorage();
    final loader = _loader(
        StorageCache(storage, const Duration(days: 1), 1 << 30),
        ImmediateExecutor());
    loader.focus.sees(const LatLng(-34.9, -56.16), 14, 0);

    final image = await _square(256);
    for (var x = 0; x < 6; x++) {
      loader.storeLater(TileIdentity(14, x, 9800), image, 0);
    }
    await _untilIdle(loader);

    expect(storage.files, hasLength(6));
    expect(storage.mostWriting, 1);
  });

  test('the camera seen again in the same place has not moved', () async {
    final focus = TileFocus()..sees(const LatLng(-34.9, -56.16), 14, 0);
    await Future.delayed(const Duration(milliseconds: 40));
    focus.sees(const LatLng(-34.9, -56.16), 14, 0);
    expect(focus.movedWithin(const Duration(milliseconds: 20)), isFalse);

    focus.sees(const LatLng(-34.9, -56.16), 14, 12);
    expect(focus.movedWithin(const Duration(milliseconds: 20)), isTrue);
  });

  test('while tiles are being drawn the engine encodes, not the executor',
      () async {
    final storage = _SlowStorage();
    final loader = _loader(
        StorageCache(storage, const Duration(days: 1), 1 << 30),
        _DroppingExecutor())
      ..drawingForTest = () => true;

    final image = await _square(256);
    for (var x = 0; x < 4; x++) {
      loader.storeLater(TileIdentity(14, x, 9800), image, 0);
    }
    await _untilIdle(loader);

    expect(storage.files, hasLength(4));
    // The same kind of file: a PNG.
    expect(storage.files.values.first.sublist(1, 4), 'PNG'.codeUnits);
  });

  test('an executor that drops the encoding stores nothing and throws nothing',
      () async {
    final storage = _SlowStorage();
    final loader = _loader(
        StorageCache(storage, const Duration(days: 1), 1 << 30),
        _DroppingExecutor());

    final image = await _square(256);
    for (var x = 0; x < 10; x++) {
      loader.storeLater(TileIdentity(14, x, 9800), image, 0);
    }
    await _untilIdle(loader);

    expect(storage.files, isEmpty);
  });
}
