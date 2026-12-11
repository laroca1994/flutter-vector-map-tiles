import 'dart:typed_data';
import 'dart:ui';

import 'package:executor_lib/executor_lib.dart';
import 'package:vector_tile_renderer/vector_tile_renderer.dart';

import 'images.dart';
import 'png_bytes.dart';
import 'tile_loader.dart' show tileProbe, tileProbeLap;

import '../../vector_map_tiles.dart';
import '../cache/storage_cache.dart';

class StorageImageCache {
  late final String themeKey;
  final StorageCache delegate;

  /// Where the PNG of a stored tile is encoded: see [encode].
  final Executor _executor;

  StorageImageCache(Theme theme, this.delegate, this._executor) {
    themeKey = '${theme.id}-v${theme.version}'
        .replaceAll(RegExp(r'[^a-zA-Z0-9.-]'), '-');
  }

  /// The stored image of [tile], decoded at [size] pixels square when given.
  ///
  /// With a [size] it is a soft tile that is asked for: the one stored soft
  /// comes first, already that size, and then the sharp one decoded smaller.
  Future<Image?> retrieve(TileIdentity tile,
      [int upStep = 0, int? size]) async {
    if (size != null) {
      final soft = await _retrieve(_key(tile, upStep, soft: true), size);
      if (soft != null) {
        return soft;
      }
    }
    return _retrieve(_key(tile, upStep), size);
  }

  /// Whether [tile] is stored, without reading it: the sharp one, or for a
  /// [soft] tile either, as [retrieve] would find it.
  Future<bool> has(TileIdentity tile, int upStep, {bool soft = false}) async =>
      (soft && await delegate.exists(_key(tile, upStep, soft: true))) ||
      await delegate.exists(_key(tile, upStep));

  Future<Image?> _retrieve(String key, int? size) async {
    final cached = await delegate.retrieve(key);
    if (cached != null) {
      try {
        return await imageFrom(bytes: cached, size: size);
      } catch (error, stack) {
        // in case the byte data is invalid, discard and remove the cached value
        // ignore: avoid_print
        print(error);
        // ignore: avoid_print
        print(stack);
        await _removeQuietly(key);
      }
    }
    return null;
  }

  /// Stores [image] as the image of [tile]; [soft] when it was drawn at less
  /// than full resolution, so that it never stands in for the sharp one.
  Future<void> put(TileIdentity tile, Image image,
      [int upStep = 0, bool soft = false]) async {
    final bytes = await encode(image);
    if (bytes != null) {
      await putBytes(tile, bytes, upStep, soft);
    }
  }

  /// [image] as it is stored, or null when the executor dropped or cancelled
  /// the job. In two steps with [putBytes] so that the probe can tell
  /// encoding from writing.
  ///
  /// Only reading the pixels back from the GPU happens here; the PNG is
  /// encoded on an isolate ([pngFromRgba]), so that several tiles can be
  /// encoded at once. The file is the same PNG the engine's codec reads.
  ///
  /// Without [onIsolate] the engine encodes it, as slow as it is (some 90 ms
  /// a sharp tile, one at a time): only the few KB of the PNG reach this
  /// isolate, and not the megabyte of pixels of each tile. That is the way
  /// that takes least from the frames while the map is being drawn.
  Future<Uint8List?> encode(Image image, {bool onIsolate = true}) async {
    final watch = tileProbe ? (Stopwatch()..start()) : null;
    if (!onIsolate) {
      final png = await image.toByteData(format: ImageByteFormat.png);
      tileProbeLap(watch, 'g_motor');
      return png?.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes);
    }
    final pixels =
        await image.toByteData(format: ImageByteFormat.rawStraightRgba);
    tileProbeLap(watch, 'g_leer');
    if (pixels == null) {
      return null;
    }
    try {
      final png = await _executor.submit(pngJob(RgbaImage.fromBytes(
          pixels.buffer.asUint8List(pixels.offsetInBytes, pixels.lengthInBytes),
          image.width,
          image.height)));
      tileProbeLap(watch, 'g_png');
      return png;
    } on CancellationException {
      return null;
    }
  }

  Future<void> putBytes(TileIdentity tile, Uint8List bytes,
          [int upStep = 0, bool soft = false]) =>
      delegate.put(_key(tile, upStep, soft: soft), bytes);

  String _key(TileIdentity tile, int upStep, {bool soft = false}) {
    final up = upStep == 0 ? '' : '-up$upStep';
    return '$themeKey-${tile.z}-${tile.x}-${tile.y}$up${soft ? '-soft' : ''}.png';
  }

  Future _removeQuietly(String key) async {
    try {
      delegate.remove(key);
    } catch (_) {}
  }
}
