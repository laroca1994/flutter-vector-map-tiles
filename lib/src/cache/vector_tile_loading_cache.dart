import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:executor_lib/executor_lib.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:vector_tile_renderer/vector_tile_renderer.dart';

import '../extensions.dart';
import '../grid/constants.dart';
import '../grid/slippy_map_translator.dart';
import '../provider_exception.dart';
import '../raster/tile_loader.dart'
    show tileProbe, tileProbeCount, tileProbeLap;
import '../tile_identity.dart';
import '../tile_providers.dart';
import '../vector_tile_provider.dart';
import 'memory_cache.dart';
import 'storage_cache.dart';

class VectorTileLoadingCache {
  final Theme _theme;
  late final String _sourcesKey;
  final MemoryTileDataCache _tileDataCache;
  final MemoryCache _memoryCache;
  final StorageCache _delegate;
  final TileProviders _providers;
  final Map<String, Future<Uint8List?>> _byteFuturesByKey = {};
  final Map<String, Future<Uint8List?>> _cacheByteFuturesByKey = {};
  final Executor _executor;
  bool _ready = false;
  final _readyCompleter = Completer<bool>();
  late final int maximumZoom;
  final _probeDecoded = <String>{};
  final Map<String, _ParentQueue> _parentQueues = {};

  VectorTileLoadingCache(this._delegate, this._memoryCache, this._tileDataCache,
      this._providers, this._executor, this._theme) {
    maximumZoom = _providers.tileProviderBySource.values
        .map((e) => e.maximumZoom)
        .reduce(max);
    _sourcesKey = _theme.tileSources.toList().sorted().join(',');
    _initialize();
  }

  Future<TileData?> retrieve(String source, TileIdentity tile,
      {required CancellationCallback cancelled,
      required bool cachedOnly}) async {
    if (!_ready) {
      await _readyCompleter.future;
    }
    return await _loadTile(source, tile, cancelled, cachedOnly);
  }

  void _initialize() async {
    final futures = _executor.submitAll(
        Job('setup theme', _setupTheme, _theme, deduplicationKey: null));
    for (final future in futures) {
      await future;
    }
    _ready = true;
    _readyCompleter.complete(true);
  }

  String _toKey(String source, TileIdentity id) =>
      '${id.z}_${id.x}_${id.y}_$source.pbf';

  Future<TileData?> _loadTile(String source, TileIdentity tile,
      CancellationCallback cancelled, bool cachedOnly) async {
    final tileKey = _toKey(source, tile);
    final cached = _tileDataCache.get(tileKey);
    if (cached != null) {
      tileProbeCount('m_en_memoria');
      return cached;
    }
    final watch = tileProbe ? (Stopwatch()..start()) : null;
    var future = cachedOnly
        ? _cacheByteFuturesByKey[tileKey]
        : _byteFuturesByKey[tileKey];
    var loaded = false;
    TileTranslation? translation;
    var dataKey = tileKey;
    if (future == null) {
      final provider = _providers.tileProviderBySource[source];
      if (provider == null || tile.z < provider.minimumZoom) {
        return _emptyTile();
      }
      final desiredZoom = min(
          max(tile.z + provider.tileOffset.zoomOffset, provider.minimumZoom),
          provider.maximumZoom);
      if (desiredZoom > tile.z) {
        return _emptyTile();
      }
      var tileToLoad = tile;
      if (tile.z != desiredZoom) {
        final translator = SlippyMapTranslator(desiredZoom);
        translation = translator.translate(tile);
        tileToLoad = translation.translated;
        dataKey = _toKey(source, tileToLoad);
      }
      loaded = true;
      future = _loadBytes(provider, dataKey, tileToLoad, cachedOnly);
      if (cachedOnly) {
        _cacheByteFuturesByKey[dataKey] = future;
      } else {
        _byteFuturesByKey[dataKey] = future;
      }
    }
    Uint8List? bytes;
    try {
      bytes = await future;
    } on ProviderException catch (error) {
      if (error.statusCode == 404 || error.statusCode == 204) {
        return _emptyTile();
      }
      rethrow;
    } finally {
      if (loaded) {
        if (cachedOnly) {
          _cacheByteFuturesByKey.remove(dataKey);
        } else {
          _byteFuturesByKey.remove(dataKey);
        }
      }
    }
    tileProbeLap(watch, 'm_bytes');
    if (bytes == null) {
      return null;
    }
    final TileData tileData;
    if (translation == null) {
      if (tileProbe) {
        tileProbeCount(
            _probeDecoded.add(dataKey) ? 'm_madre_nueva' : 'm_madre_otra_vez');
        if (_probeDecoded.length > 2000) _probeDecoded.clear();
      }
      final name = '$tileKey/${_theme.id}/$_sourcesKey';
      tileData = await _executor.submit(Job(
          name,
          _createTile,
          _ThemeTile(
              source: source,
              themeId: _theme.id,
              bytes: bytes,
              translation: null),
          cancelled: cancelled,
          deduplicationKey: name));
    } else {
      tileData =
          await _cutFromParent(dataKey, tileKey, translation, bytes, cancelled);
    }
    tileProbeLap(watch, 'm_decodificar');
    _tileDataCache.put(tileKey, tileData);
    return tileData;
  }

  /// Done in the same turn that hands out the batch's tiles, so a piece
  /// asked for after that does not join a batch that already ended.
  void _endBatch(_ParentQueue queue) {
    queue.inFlight.clear();
    queue.busy = false;
  }

  void _nextBatch(String queueKey, _ParentQueue queue, String dataKey) {
    if (queue.busy) {
      return;
    }
    if (queue.waiting.isEmpty) {
      _parentQueues.remove(queueKey);
    } else {
      _sendBatch(queueKey, queue, dataKey);
    }
  }

  /// A piece of a parent tile, cut out in a batch with the other pieces of
  /// that parent asked for meanwhile: **the parent is decoded once per
  /// batch, not once per piece**. Following the map at z17 every z14 parent
  /// has up to 64 pieces, and each piece used to send the parent's bytes to
  /// the pool and decode it whole; the pool shares its heap with the UI
  /// isolate, so that garbage was pauses on screen. Nothing outlives a batch
  /// (keeping decoded parents alive was worse, see [_decode]).
  ///
  /// A piece of a parent with no batch in flight goes out at once; while one
  /// is in flight, the pieces that arrive wait and go out together when it
  /// ends. Asking twice for the same piece shares one result.
  Future<TileData> _cutFromParent(
      String dataKey,
      String tileKey,
      TileTranslation translation,
      Uint8List bytes,
      CancellationCallback cancelled) {
    final queueKey = '$dataKey/${_theme.id}/$_sourcesKey';
    final queue = _parentQueues.putIfAbsent(queueKey, () => _ParentQueue());
    final piece = queue.inFlight[tileKey] ??
        queue.waiting
            .putIfAbsent(tileKey, () => _Piece(tileKey, translation, bytes));
    final waiter = _PieceWaiter(cancelled);
    piece.waiters.add(waiter);
    if (!queue.busy) {
      _sendBatch(queueKey, queue, dataKey);
    }
    return waiter.completer.future;
  }

  void _sendBatch(String queueKey, _ParentQueue queue, String dataKey) {
    final pieces = <_Piece>[];
    for (final piece in queue.waiting.values) {
      piece.waiters.removeWhere((waiter) {
        if (waiter.cancelled()) {
          waiter.completer.completeError(CancellationException());
          return true;
        }
        return false;
      });
      if (piece.waiters.isNotEmpty) {
        pieces.add(piece);
      }
    }
    queue.waiting.clear();
    if (pieces.isEmpty) {
      _parentQueues.remove(queueKey);
      return;
    }
    queue.busy = true;
    for (final piece in pieces) {
      queue.inFlight[piece.tileKey] = piece;
    }
    if (tileProbe) {
      // Decodings for real: one per batch.
      tileProbeCount(
          _probeDecoded.add(dataKey) ? 'm_madre_nueva' : 'm_madre_otra_vez');
      if (_probeDecoded.length > 2000) _probeDecoded.clear();
      // How many pieces each batch carried: the sum per second; divided by
      // the decodings above, the mean pieces per batch.
      for (var i = 0; i < pieces.length; i++) {
        tileProbeCount('m_piezas_tanda');
      }
    }
    final job = Job(
        '$queueKey/${pieces.length}',
        _createTiles,
        _ParentPieces(
            themeId: _theme.id,
            bytes: pieces.first.bytes,
            translations: [for (final piece in pieces) piece.translation]),
        cancelled: () => pieces.every(
            (piece) => piece.waiters.every((waiter) => waiter.cancelled())),
        deduplicationKey: null);
    _executor.submit(job).then((tiles) {
      _endBatch(queue);
      for (var i = 0; i < pieces.length; i++) {
        for (final waiter in pieces[i].waiters) {
          waiter.completer.complete(tiles[i]);
        }
      }
      _nextBatch(queueKey, queue, dataKey);
    }, onError: (Object error, StackTrace stack) {
      _endBatch(queue);
      for (final piece in pieces) {
        if (error is CancellationException) {
          // Cancelled while every piece was: a waiter that came after that
          // still wants its piece, in the next batch.
          final live = [
            for (final waiter in piece.waiters)
              if (!waiter.cancelled()) waiter
          ];
          if (live.isNotEmpty) {
            queue.waiting
                .putIfAbsent(piece.tileKey,
                    () => _Piece(piece.tileKey, piece.translation, piece.bytes))
                .waiters
                .addAll(live);
          }
          for (final waiter in piece.waiters) {
            if (!live.contains(waiter)) {
              waiter.completer.completeError(error, stack);
            }
          }
        } else {
          for (final waiter in piece.waiters) {
            waiter.completer.completeError(error, stack);
          }
        }
      }
      _nextBatch(queueKey, queue, dataKey);
    });
  }

  Future<Uint8List?> _loadBytes(VectorTileProvider provider, String key,
      TileIdentity tile, bool cachedOnly) async {
    var bytes = _memoryCache.get(key) ?? await _delegate.retrieve(key);
    if (bytes == null && !cachedOnly) {
      bytes = await provider.provide(tile);
      _memoryCache.put(key, bytes);
      await _delegate.put(key, bytes);
    }
    return bytes;
  }

  TileData _emptyTile() => TileFactory(_theme, const Logger.noop())
      .createTileData(VectorTile(layers: []));
}

class _ThemeTile {
  final String source;
  final String themeId;
  final Uint8List bytes;
  final TileTranslation? translation;

  _ThemeTile(
      {required this.source,
      required this.themeId,
      required this.bytes,
      required this.translation});
}

class _ParentPieces {
  final String themeId;
  final Uint8List bytes;
  final List<TileTranslation> translations;

  _ParentPieces(
      {required this.themeId, required this.bytes, required this.translations});
}

/// The pieces of one parent: those waiting for the next batch and those in
/// the batch in flight.
class _ParentQueue {
  bool busy = false;
  final Map<String, _Piece> waiting = {};
  final Map<String, _Piece> inFlight = {};
}

class _Piece {
  final String tileKey;
  final TileTranslation translation;
  final Uint8List bytes;
  final List<_PieceWaiter> waiters = [];

  _Piece(this.tileKey, this.translation, this.bytes);
}

class _PieceWaiter {
  final CancellationCallback cancelled;
  final completer = Completer<TileData>();

  _PieceWaiter(this.cancelled);
}

final _themeById = <String, Theme>{};

Future<void> _setupTheme(Theme theme) async {
  _themeById[theme.id] = theme;
}

/// **Nothing keeps a decoded parent**: each batch of pieces decodes it again
/// (see [VectorTileLoadingCache._cutFromParent]). Past the source's top zoom
/// a tile is cut out of a parent —a z17 tile is one of 64 pieces of its
/// z14— and that decoding was half of a tile's data time on a moto g06
/// (24-11). Keeping the last decoded parents in each pool isolate made a
/// piece cost 0–3 ms, but the pool shares its heap with the UI isolate: with
/// sixteen decoded parents alive, following a bus on the tilted map had more
/// than twice the frames over 100 ms with short build times (8 → 19 in one
/// A/B), the mark of collections stopping every isolate. A slower tile in the
/// background is better than a stutter on screen.
TileData _decode(String themeId, Uint8List bytes) =>
    TileFactory(_themeById[themeId]!, const Logger.noop())
        .createTileData(VectorTileReader().read(bytes));

TileData _createTile(_ThemeTile themeTile) {
  final translation = themeTile.translation;
  final watch = tileProbe ? (Stopwatch()..start()) : null;
  var tileData = _decode(themeTile.themeId, themeTile.bytes);
  final decodeMs = watch?.elapsedMilliseconds;
  if (translation != null) {
    tileData = _cutPiece(tileData, translation);
  }
  if (watch != null) {
    // Desde el isolate: lo que cuesta de verdad, sin la espera ni el viaje.
    debugPrint('[madre] decodificar=$decodeMs '
        'recortar=${watch.elapsedMilliseconds - decodeMs!}');
  }
  return tileData;
}

/// The pieces of one parent, in the order of [_ParentPieces.translations],
/// from a single decoding of the parent. Clipping and translating build new
/// objects, so every piece is cut out of the same parent safely.
List<TileData> _createTiles(_ParentPieces parentPieces) {
  final watch = tileProbe ? (Stopwatch()..start()) : null;
  final parent = _decode(parentPieces.themeId, parentPieces.bytes);
  final decodeMs = watch?.elapsedMilliseconds;
  final tiles = [
    for (final translation in parentPieces.translations)
      _cutPiece(parent, translation),
  ];
  if (watch != null) {
    debugPrint('[madre] piezas=${tiles.length} decodificar=$decodeMs '
        'recortar=${watch.elapsedMilliseconds - decodeMs!}');
  }
  return tiles;
}

TileData _cutPiece(TileData parent, TileTranslation translation) {
  if (parent.layers.isEmpty) {
    return parent;
  }
  final clipSize = tileSize.width / translation.fraction;
  final dx = (translation.xOffset * clipSize);
  final dy = (translation.yOffset * clipSize);
  final clip = Rectangle(dx, dy, clipSize, clipSize);
  var transformed = TileClip(bounds: clip).clip(parent);
  if (clip.left > 0.0 || clip.top > 0.0 || translation.fraction != 1.0) {
    transformed =
        TileTranslate(clip.topLeft * -1, scale: translation.fraction.toDouble())
            .translate(transformed);
  }
  return transformed;
}
