import 'dart:async';
import 'dart:typed_data';

import 'package:executor_lib/executor_lib.dart';
import 'package:test/test.dart';
import 'package:vector_map_tiles/src/cache/byte_storage.dart';
import 'package:vector_map_tiles/src/cache/memory_cache.dart';
import 'package:vector_map_tiles/src/cache/storage_cache.dart';
import 'package:vector_map_tiles/src/cache/vector_tile_loading_cache.dart';
import 'package:vector_map_tiles/src/provider_exception.dart';
import 'package:vector_map_tiles/src/tile_identity.dart';
import 'package:vector_map_tiles/src/tile_offset.dart';
import 'package:vector_map_tiles/src/tile_providers.dart';
import 'package:vector_map_tiles/src/vector_tile_provider.dart';
import 'package:vector_tile_renderer/vector_tile_renderer.dart';

/// The pieces of a parent are cut out in batches: one decoding per batch,
/// the same pieces as one by one.
void main() {
  late _HeldExecutor executor;
  late VectorTileLoadingCache cache;

  setUp(() async {
    executor = _HeldExecutor();
    cache = _newCache(executor);
  });

  Future<TileData?> piece(VectorTileLoadingCache cache, int x, int y,
          {bool Function()? cancelled}) =>
      cache.retrieve(_source, TileIdentity(16, x, y),
          cancelled: cancelled ?? () => false, cachedOnly: false);

  /// Every piece asked for alone, each in its own batch.
  Future<List<String>> alone(int x, int y, {int z = 16}) async {
    final cache = _newCache(_HeldExecutor(runAtOnce: true));
    return _describe((await cache.retrieve(_source, TileIdentity(z, x, y),
        cancelled: () => false, cachedOnly: false))!);
  }

  test('pieces asked for while a batch is in flight go out in one batch',
      () async {
    final first = piece(cache, 0, 0);
    await pumpEventQueue();
    expect(executor.pending, hasLength(1));

    final others = [
      for (var x = 0; x < 4; x++)
        for (var y = 0; y < 4; y++)
          if (x != 0 || y != 0) (x, y, piece(cache, x, y)),
    ];
    await pumpEventQueue();
    expect(executor.pending, hasLength(1));

    await executor.runPending();
    await pumpEventQueue();
    expect(executor.pending, hasLength(1));
    expect(executor.pending.single.name, endsWith('/15'));
    await executor.runPending();

    expect(executor.submitted, 2);
    expect(_describe((await first)!), await alone(0, 0));
    final seen = <String>{};
    for (final (x, y, future) in others) {
      final described = _describe((await future)!);
      expect(described, await alone(x, y), reason: 'piece $x,$y');
      seen.add(described.join('|'));
    }
    // The pieces are not all the same: each one is its own cut.
    expect(seen.length, greaterThan(4));
  });

  test('a piece cancelled before its batch goes out is left out', () async {
    final first = piece(cache, 0, 0);
    await pumpEventQueue();
    final cancelled = piece(cache, 1, 0, cancelled: () => true);
    final kept = piece(cache, 2, 0);
    final leftOut =
        expectLater(cancelled, throwsA(isA<CancellationException>()));
    await pumpEventQueue();

    await executor.runPending();
    await pumpEventQueue();
    expect(executor.pending.single.name, endsWith('/1'));
    await executor.runPending();

    expect(executor.submitted, 2);
    await first;
    await leftOut;
    expect(_describe((await kept)!), await alone(2, 0));
  });

  test('a batch whose pieces are all cancelled is not decoded', () async {
    var gone = false;
    final first = piece(cache, 0, 0, cancelled: () => gone);
    await pumpEventQueue();
    gone = true;
    final cancelled = expectLater(first, throwsA(isA<CancellationException>()));

    await executor.runPending();

    await cancelled;
    expect(executor.ran, 0);
  });

  test('the same piece asked for twice shares one result', () async {
    final first = piece(cache, 0, 0);
    final firstAgain = piece(cache, 0, 0);
    await pumpEventQueue();
    final second = piece(cache, 1, 1);
    final secondAgain = piece(cache, 1, 1);
    await pumpEventQueue();

    await executor.runPending();
    await pumpEventQueue();
    expect(executor.pending.single.name, endsWith('/1'));
    await executor.runPending();

    expect(executor.submitted, 2);
    expect(identical(await first, await firstAgain), isTrue);
    expect(identical(await second, await secondAgain), isTrue);
  });

  test('pieces of two parents do not mix', () async {
    // x 0..3 are pieces of the parent 14/0/0, x 4..7 of 14/1/0.
    final a = piece(cache, 0, 0);
    final b = piece(cache, 4, 0);
    await pumpEventQueue();
    expect(executor.pending, hasLength(2));
    final a2 = piece(cache, 1, 0);
    final b2 = piece(cache, 5, 0);
    await pumpEventQueue();

    await executor.runPending();
    await pumpEventQueue();
    expect(executor.pending, hasLength(2));
    expect(
        executor.pending.map((job) => job.name), everyElement(endsWith('/1')));
    await executor.runPending();

    expect(executor.submitted, 4);
    expect(_describe((await a)!), await alone(0, 0));
    expect(_describe((await b)!), await alone(4, 0));
    expect(_describe((await a2)!), await alone(1, 0));
    expect(_describe((await b2)!), await alone(5, 0));
    expect(_describe((await a)!), isNot(_describe((await b)!)));
  });

  group('one download per parent', () {
    late _SlowProvider provider;
    late VectorTileLoadingCache cache;

    setUp(() {
      provider = _SlowProvider();
      cache = _newCache(_HeldExecutor(runAtOnce: true), provider: provider);
    });

    // z17 x 0..7, y 0..7 are pieces of the parent 14/0/0.
    Future<TileData?> child(int x, int y) => cache.retrieve(
        _source, TileIdentity(17, x, y),
        cancelled: () => false, cachedOnly: false);

    test('pieces of one parent asked for at once download it once', () async {
      final children = [for (var x = 0; x < 7; x++) (x, child(x, x))];
      await pumpEventQueue();
      expect(provider.asked, [TileIdentity(14, 0, 0)]);

      provider.answer();
      for (final (x, future) in children) {
        expect(_describe((await future)!), await alone(x, x, z: 17),
            reason: 'piece $x,$x');
      }
      expect(provider.asked, hasLength(1));
    });

    test('a failed download fails every piece and is not kept', () async {
      final children = [for (var x = 0; x < 7; x++) child(x, 0)];
      final failed = [
        for (final future in children)
          expectLater(future, throwsA(isA<ProviderException>()))
      ];
      await pumpEventQueue();
      expect(provider.asked, hasLength(1));

      provider.fail();
      await Future.wait(failed);

      final again = child(1, 0);
      await pumpEventQueue();
      expect(provider.asked, hasLength(2));
      provider.answer();
      expect(_describe((await again)!), await alone(1, 0, z: 17));
    });
  });
}

const _source = 'streets';

VectorTileLoadingCache _newCache(Executor executor,
        {VectorTileProvider? provider}) =>
    VectorTileLoadingCache(
    StorageCache(_NoStorage(), const Duration(days: 1), 1 << 20),
    MemoryCache(maxSizeBytes: 1 << 20),
    MemoryTileDataCache(maxSize: 100),
    TileProviders({_source: provider ?? _ParentProvider()}),
    executor,
    ThemeReader().read({
      'version': 8,
      'sources': {
        _source: {'type': 'vector'}
      },
      'layers': [
        {
          'id': 'roads',
          'type': 'line',
          'source': _source,
          'source-layer': 'roads',
          'paint': {'line-color': '#000000'},
        },
        {
          'id': 'places',
          'type': 'circle',
          'source': _source,
          'source-layer': 'places',
          'paint': {'circle-color': '#000000'},
        },
      ],
    }));

/// What a tile holds, to compare two tiles: layers, features and points.
List<String> _describe(TileData tile) => [
      for (final layer in tile.layers)
        for (final feature in layer.features)
          '${layer.name} ${feature.type.name} ${switch (feature.type) {
            TileFeatureType.point => feature.points.toList(),
            TileFeatureType.linestring => [
                for (final line in feature.lines) line.points
              ],
            _ => [
                for (final polygon in feature.polygons)
                  [for (final ring in polygon.rings) ring.points]
              ],
          }}',
    ];

/// Holds the jobs until [runPending] runs them, like a busy pool.
class _HeldExecutor extends Executor {
  final bool runAtOnce;
  final pending = <Job<dynamic, dynamic>>[];
  final _runs = <void Function()>[];
  var submitted = 0;
  var ran = 0;
  var _disposed = false;

  _HeldExecutor({this.runAtOnce = false});

  @override
  Future<R> submit<Q, R>(Job<Q, R> job) {
    submitted++;
    final completer = Completer<R>();
    pending.add(job);
    _runs.add(() {
      if (job.isCancelled) {
        completer.completeError(CancellationException());
        return;
      }
      ran++;
      completer.complete(job.computeFunction(job.value));
    });
    if (runAtOnce) {
      runPending();
    }
    return completer.future;
  }

  Future<void> runPending() async {
    final runs = [..._runs];
    pending.clear();
    _runs.clear();
    for (final run in runs) {
      run();
    }
    await pumpEventQueue();
  }

  @override
  List<Future<R>> submitAll<Q, R>(Job<Q, R> job) =>
      [Future.value(job.computeFunction(job.value))];

  @override
  void dispose() => _disposed = true;

  @override
  bool get disposed => _disposed;
}

class _NoStorage implements ByteStorage {
  @override
  Future<void> delete(String path) async {}

  @override
  Future<bool> exists(String key) async => false;

  @override
  Future<List<ByteStorageEntry>> list() async => [];

  @override
  Future<Uint8List?> read(String path) async => null;

  @override
  Future<void> write(String path, Uint8List bytes) async {}
}

/// z14 tiles with a diagonal, a horizontal line and some points, all moved
/// by the tile's x so that two parents differ.
class _ParentProvider extends VectorTileProvider {
  @override
  int get maximumZoom => 14;

  @override
  int get minimumZoom => 0;

  @override
  TileOffset get tileOffset => TileOffset.DEFAULT;

  @override
  Future<Uint8List> provide(TileIdentity tile) async {
    final shift = tile.x * 300;
    return _tile([
      _layer('roads', [
        _feature(2, _line([(0, shift), (4096, 4096 - shift)])),
        _feature(2, _line([(0, 1000 + shift), (4096, 1000 + shift)])),
        _feature(2, _line([(200, 0), (200 + shift, 4096)])),
      ]),
      _layer('places', [
        _feature(1, _points([(100 + shift, 100), (1500, 2600 - shift)])),
        _feature(1, _points([(3000, 3000), (3500 - shift, 600)])),
      ]),
    ]);
  }
}

/// A [_ParentProvider] that answers when told to, and counts what it was
/// asked for.
class _SlowProvider extends _ParentProvider {
  final asked = <TileIdentity>[];
  final _waiting = <(TileIdentity, Completer<Uint8List>)>[];

  @override
  Future<Uint8List> provide(TileIdentity tile) {
    asked.add(tile);
    final completer = Completer<Uint8List>();
    _waiting.add((tile, completer));
    return completer.future;
  }

  void answer() {
    for (final (tile, completer) in _take()) {
      completer.complete(super.provide(tile));
    }
  }

  void fail() {
    for (final (_, completer) in _take()) {
      completer.completeError(ProviderException(
          message: 'down', statusCode: 503, retryable: Retryable.retry));
    }
  }

  List<(TileIdentity, Completer<Uint8List>)> _take() {
    final taken = [..._waiting];
    _waiting.clear();
    return taken;
  }
}

// A tiny encoder of the vector tile protobuf, enough for these tests.

Uint8List _tile(List<List<int>> layers) =>
    Uint8List.fromList([for (final layer in layers) ..._bytesField(3, layer)]);

List<int> _layer(String name, List<List<int>> features) => [
      ..._varintField(15, 2),
      ..._bytesField(1, name.codeUnits),
      for (final feature in features) ..._bytesField(2, feature),
      ..._varintField(5, 4096),
    ];

List<int> _feature(int type, List<int> geometry) => [
      ..._varintField(3, type),
      ..._bytesField(4, [for (final value in geometry) ..._varint(value)]),
    ];

List<int> _line(List<(int, int)> points) {
  final (x0, y0) = points.first;
  final geometry = [_command(1, 1), _zigzag(x0), _zigzag(y0)];
  geometry.add(_command(2, points.length - 1));
  for (var i = 1; i < points.length; i++) {
    geometry.add(_zigzag(points[i].$1 - points[i - 1].$1));
    geometry.add(_zigzag(points[i].$2 - points[i - 1].$2));
  }
  return geometry;
}

List<int> _points(List<(int, int)> points) {
  final geometry = [_command(1, points.length)];
  var (x, y) = (0, 0);
  for (final (px, py) in points) {
    geometry.add(_zigzag(px - x));
    geometry.add(_zigzag(py - y));
    (x, y) = (px, py);
  }
  return geometry;
}

int _command(int id, int count) => (id & 7) | (count << 3);

int _zigzag(int n) => (n << 1) ^ (n >> 31);

List<int> _varintField(int field, int value) =>
    [..._varint(field << 3), ..._varint(value)];

List<int> _bytesField(int field, List<int> bytes) =>
    [..._varint(field << 3 | 2), ..._varint(bytes.length), ...bytes];

List<int> _varint(int value) {
  final bytes = <int>[];
  while (value >= 0x80) {
    bytes.add((value & 0x7f) | 0x80);
    value >>= 7;
  }
  bytes.add(value);
  return bytes;
}
