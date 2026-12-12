import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_map/flutter_map.dart' show Epsg3857, MapEventSource;
import 'package:latlong2/latlong.dart';
import 'package:test/test.dart';
import 'package:vector_map_tiles/src/cache/byte_storage.dart';
import 'package:vector_map_tiles/src/cache/storage_cache.dart';
import 'package:vector_map_tiles/src/raster/prewarm.dart';
import 'package:vector_map_tiles/src/raster/storage_image_cache.dart';
import 'package:vector_map_tiles/src/raster/tile_priority.dart';
import 'package:vector_map_tiles/src/tile_identity.dart';
import 'package:vector_tile_renderer/vector_tile_renderer.dart'
    show ProvidedThemes;
import 'package:executor_lib/executor_lib.dart';

class _Files implements ByteStorage {
  final files = <String, Uint8List>{};
  var reads = 0;

  @override
  Future<void> write(String path, Uint8List bytes) async => files[path] = bytes;

  @override
  Future<Uint8List?> read(String path) async {
    reads++;
    return files[path];
  }

  @override
  Future<void> delete(String path) async => files.remove(path);

  @override
  Future<bool> exists(String key) async => files.containsKey(key);

  @override
  Future<List<ByteStorageEntry>> list() async => [];
}

/// How long the camera has to be still, as the loader has it.
const _still = Duration(seconds: 1);

/// A [Prewarm] whose drawing is only counted, and the tiles it drew.
(Prewarm, List<TileIdentity>) _prewarm(TileFocus focus,
    {required bool Function() quiet,
    Set<TileIdentity> stored = const {},
    List<String>? counts}) {
  final drawn = <TileIdentity>[];
  final prewarm = Prewarm(
      focus: focus,
      quiet: quiet,
      // What was drawn is stored, as the loader does before the next.
      stored: (tile, _, __) async =>
          stored.contains(tile) || drawn.contains(tile),
      draw: (tile, _, __, ___) async {
        drawn.add(tile);
        await Future<void>.delayed(const Duration(milliseconds: 2));
      },
      every: Duration.zero,
      quietCheckEvery: const Duration(milliseconds: 5),
      slot: () async {},
      onCount: counts?.add);
  return (prewarm, drawn);
}

/// flutter_map holding the tiles of [box] at [z].
void _hold(Prewarm prewarm, TileBox box, int z) {
  for (var x = box.minX; x <= box.maxX; x++) {
    for (var y = box.minY; y <= box.maxY; y++) {
      prewarm.asked(x, y, z, 256, 0, () => false);
    }
  }
}

Future<void> _settle() =>
    Future<void>.delayed(const Duration(milliseconds: 80));

void main() {
  group('the tiles of the levels farther out', () {
    test('one level, then the next, each as many tiles across as the box', () {
      final tiles = prewarmTiles((minX: 100, minY: 200, maxX: 103, maxY: 203),
          16, 2, (_, __, ___) => 0);
      final z15 = tiles.where((t) => t.z == 15).toList();
      final z14 = tiles.where((t) => t.z == 14).toList();
      expect(tiles.length, z15.length + z14.length);
      expect(tiles.indexWhere((t) => t.z == 14), z15.length);
      // Box centred on 102, 202: at z15 on 51, 101, four across.
      expect(z15.map((t) => t.x).toSet(), {49, 50, 51, 52});
      expect(z15.map((t) => t.y).toSet(), {99, 100, 101, 102});
      // On 25.5 at z14: off the grid, it takes one more.
      expect(z14.map((t) => t.x).toSet(), {23, 24, 25, 26, 27});
    });

    test('the nearest to the focus first', () {
      final focus = TileFocus()
        ..crs = const Epsg3857()
        ..at = const LatLng(-34.9, -56.16);
      const box = (minX: 22100, minY: 39500, maxX: 22110, maxY: 39510);
      final tiles =
          prewarmTiles(box, 16, 1, (x, y, z) => focus.distanceTo(x, y, z, 256));
      final distances = [
        for (final t in tiles) focus.distanceTo(t.x, t.y, t.z, 256),
      ];
      expect(distances, [...distances]..sort());
    });

    test('never out of the zoom, nor under zoom 1', () {
      final tiles = prewarmTiles(
          (minX: 0, minY: 0, maxX: 3, maxY: 3), 2, 3, (_, __, ___) => 0);
      expect(tiles.map((t) => t.z).toSet(), {1});
      expect(tiles, hasLength(4));
      for (final t in tiles) {
        expect(t.x, inInclusiveRange(0, 1));
        expect(t.y, inInclusiveRange(0, 1));
      }
    });
  });

  group('drawing ahead', () {
    test('off by default', () async {
      final (prewarm, drawn) = _prewarm(TileFocus(), quiet: () => true);
      _hold(prewarm, (minX: 10, minY: 10, maxX: 11, maxY: 11), 10);
      await _settle();
      expect(drawn, isEmpty);
    });

    test('draws every tile of the levels asked for with the map quiet',
        () async {
      final focus = TileFocus()..prewarmLevels = 2;
      final (prewarm, drawn) = _prewarm(focus, quiet: () => true);
      _hold(prewarm, (minX: 10, minY: 10, maxX: 11, maxY: 11), 10);
      await _settle();
      expect(
          drawn,
          hasLength(prewarmTiles((minX: 10, minY: 10, maxX: 11, maxY: 11), 10,
              2, (_, __, ___) => 0).length));
      expect(drawn.toSet().length, drawn.length);
    });

    test('does not start while the map is not quiet, and goes on once it is',
        () async {
      final focus = TileFocus()..prewarmLevels = 1;
      var quiet = false;
      final (prewarm, drawn) = _prewarm(focus, quiet: () => quiet);
      _hold(prewarm, (minX: 10, minY: 10, maxX: 11, maxY: 11), 10);
      await _settle();
      expect(drawn, isEmpty);
      quiet = true;
      await _settle();
      expect(drawn, isNotEmpty);
    });

    test('stops when the map is no longer quiet', () async {
      final focus = TileFocus()..prewarmLevels = 2;
      var quiet = true;
      final counts = <String>[];
      final (prewarm, drawn) =
          _prewarm(focus, quiet: () => quiet, counts: counts);
      _hold(prewarm, (minX: 100, minY: 100, maxX: 115, maxY: 115), 12);
      await Future<void>.delayed(const Duration(milliseconds: 10));
      quiet = false;
      await Future<void>.delayed(const Duration(milliseconds: 5));
      final before = drawn.length;
      await _settle();
      expect(drawn.length, before);
      expect(before, greaterThan(0));
      expect(counts, contains('pre_corte'));
      quiet = true;
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(drawn.length, greaterThan(before));
      expect(drawn.toSet().length, drawn.length);
    });

    test('skips the stored ones', () async {
      final focus = TileFocus()..prewarmLevels = 1;
      const box = (minX: 10, minY: 10, maxX: 11, maxY: 11);
      final all = prewarmTiles(box, 10, 1, (_, __, ___) => 0);
      final counts = <String>[];
      final (prewarm, drawn) = _prewarm(focus,
          quiet: () => true, stored: {all.first}, counts: counts);
      _hold(prewarm, box, 10);
      await _settle();
      expect(drawn, isNot(contains(all.first)));
      expect(drawn, hasLength(all.length - 1));
      expect(counts.where((c) => c == 'pre_estaba'), hasLength(1));
    });

    test('a failed tile is skipped, and the next ones drawn', () async {
      final focus = TileFocus()..prewarmLevels = 1;
      final tried = <TileIdentity>[];
      final prewarm = Prewarm(
          focus: focus,
          quiet: () => true,
          stored: (_, __, ___) async => false,
          draw: (tile, _, __, ___) async {
            tried.add(tile);
            throw 'No tile: $tile';
          },
          every: Duration.zero,
          slot: () async {});
      const box = (minX: 10, minY: 10, maxX: 11, maxY: 11);
      _hold(prewarm, box, 10);
      await _settle();
      expect(
          tried, hasLength(prewarmTiles(box, 10, 1, (_, __, ___) => 0).length));
      expect(tried.toSet().length, tried.length);
    });

    test('only the tiles flutter_map still holds make the box', () async {
      final focus = TileFocus()..prewarmLevels = 1;
      final (prewarm, drawn) = _prewarm(focus, quiet: () => true);
      // Let go of: far away, it would widen the box.
      prewarm.asked(900, 900, 10, 256, 0, () => true);
      _hold(prewarm, (minX: 10, minY: 10, maxX: 11, maxY: 11), 10);
      await _settle();
      expect(drawn.every((t) => t.x < 10 && t.y < 10), isTrue);
    });
  });

  test('whether a tile is stored, without reading it', () async {
    final files = _Files();
    final cache = StorageImageCache(
        ProvidedThemes.lightTheme(),
        StorageCache(files, const Duration(days: 1), 1 << 30),
        ImmediateExecutor());
    final tile = TileIdentity(14, 5, 6);
    expect(await cache.has(tile, 0), isFalse);
    await cache.putBytes(tile, Uint8List(4), 0, true);
    expect(await cache.has(tile, 0, soft: true), isTrue);
    expect(await cache.has(tile, 0), isFalse);
    expect(await cache.has(tile, 1, soft: true), isFalse);
    await cache.putBytes(tile, Uint8List(4), 0);
    expect(await cache.has(tile, 0), isTrue);
    expect(await cache.has(TileIdentity(14, 5, 7), 0, soft: true), isFalse);
    expect(files.reads, 0);
  });

  group('quiet enough to draw ahead', () {
    /// A [Prewarm] quiet as the loader has it, with nothing asked for or
    /// stored by flutter_map: only a hand or the camera moving stops it.
    (Prewarm, List<TileIdentity>) untouched(TileFocus focus) => _prewarm(focus,
        quiet: () => prewarmQuiet(focus,
            outstanding: 0, storesIdle: true, cameraStillFor: _still));

    test(
        'with the camera moving no tile starts, and a second after it stops '
        'it goes on where it was', () async {
      final focus = TileFocus()..prewarmLevels = 3;
      final (prewarm, drawn) = untouched(focus);
      _hold(prewarm, (minX: 100, minY: 100, maxX: 115, maxY: 115), 12);
      await Future<void>.delayed(const Duration(milliseconds: 10));
      final before = List.of(drawn);
      expect(before, isNotEmpty);
      // The camera following a bus: it moves on every frame.
      var lng = -56.16;
      final moving = Timer.periodic(const Duration(milliseconds: 5),
          (_) => focus.sees(LatLng(-34.9, lng += 0.0001), 12, 0));
      addTearDown(moving.cancel);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final atStart = drawn.length;
      await Future<void>.delayed(const Duration(milliseconds: 600));
      expect(focus.movedWithin(const Duration(milliseconds: 50)), isTrue);
      expect(drawn, hasLength(atStart));
      moving.cancel();
      await Future<void>.delayed(const Duration(milliseconds: 600));
      expect(drawn, hasLength(atStart));
      await Future<void>.delayed(const Duration(milliseconds: 600));
      expect(drawn.length, greaterThan(atStart));
      // Where it was: the plan goes on, nothing drawn twice.
      expect(drawn.toSet().length, drawn.length);
      expect(drawn.take(before.length), before);
    });

    test('a hand stops it, and a second later it goes on', () async {
      final focus = TileFocus()..prewarmLevels = 3;
      final (prewarm, drawn) = untouched(focus);
      _hold(prewarm, (minX: 100, minY: 100, maxX: 115, maxY: 115), 12);
      await Future<void>.delayed(const Duration(milliseconds: 10));
      focus.touched();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      final before = drawn.length;
      expect(before, greaterThan(0));
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(drawn.length, before);
      await Future<void>.delayed(const Duration(milliseconds: 900));
      expect(drawn.length, greaterThan(before));
    });

    test(
        'not with jobs of flutter_map outstanding, nor while storing, nor '
        'with the camera moved a moment ago', () {
      final focus = TileFocus();
      bool quiet({int outstanding = 0, bool storesIdle = true}) =>
          prewarmQuiet(focus,
              outstanding: outstanding,
              storesIdle: storesIdle,
              cameraStillFor: _still);
      expect(quiet(), isTrue);
      expect(quiet(outstanding: 1), isFalse);
      expect(quiet(storesIdle: false), isFalse);
      focus.sees(const LatLng(-34.9, -56.16), 14, 0);
      expect(quiet(), isFalse);
    });

    test('what counts as a hand', () {
      const hands = {
        MapEventSource.dragStart,
        MapEventSource.onDrag,
        MapEventSource.dragEnd,
        MapEventSource.multiFingerGestureStart,
        MapEventSource.onMultiFinger,
        MapEventSource.multiFingerEnd,
        MapEventSource.doubleTap,
        MapEventSource.doubleTapHold,
        MapEventSource.flingAnimationController,
        MapEventSource.doubleTapZoomAnimationController,
        MapEventSource.scrollWheel,
        MapEventSource.cursorKeyboardRotation,
        MapEventSource.keyboard,
      };
      for (final source in MapEventSource.values) {
        expect(isHandSource(source), hands.contains(source), reason: '$source');
      }
    });
  });
}
