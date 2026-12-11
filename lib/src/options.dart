import 'package:flutter/widgets.dart' show Alignment;
import 'package:flutter_map/flutter_map.dart' show TileUpdateTransformer;
import 'package:latlong2/latlong.dart' show LatLng;
import 'package:vector_tile_renderer/vector_tile_renderer.dart';

import 'io/io.dart';
import 'style/style.dart';
import 'tile_offset.dart';
import 'tile_providers.dart';
import 'vector_tile_controller.dart';
import 'vector_tile_layer.dart' as vmt;
import 'vector_tile_layer_mode.dart';

class VectorTileLayerOptions {
  final VectorTileController? controller;
  final TileProviders tileProviders;
  final Theme theme;
  final SpriteStyle? sprites;
  final Duration fileCacheTtl;
  final int fileCacheMaximumSizeInBytes;
  final int memoryTileCacheMaxSize;
  final int memoryTileDataCacheMaxSize;
  final int textCacheMaxSize;
  final bool showTileDebugInfo;
  final bool logCacheStats;
  final Theme? backgroundTheme;
  final Duration tileDelay;
  final int concurrency;
  final int maximumTileSubstitutionDifference;
  final TileOffset tileOffset;
  final VectorTileLayerMode layerMode;
  final double? maximumZoom;
  final Future<Directory> Function()? cacheFolder;
  final TileUpdateTransformer? tileUpdateTransformer;
  final Alignment tileFocus;
  final LatLng? tileFocusAt;
  final double? sharpTileRadius;
  final int prewarmZoomOutLevels;

  VectorTileLayerOptions(vmt.VectorTileLayer layer)
      : controller = layer.controller,
        tileProviders = layer.tileProviders,
        theme = layer.theme,
        sprites = layer.sprites,
        fileCacheTtl = layer.fileCacheTtl,
        fileCacheMaximumSizeInBytes = layer.fileCacheMaximumSizeInBytes,
        memoryTileCacheMaxSize = layer.memoryTileCacheMaxSize,
        memoryTileDataCacheMaxSize = layer.memoryTileDataCacheMaxSize,
        textCacheMaxSize = layer.textCacheMaxSize,
        showTileDebugInfo = layer.showTileDebugInfo,
        logCacheStats = layer.logCacheStats,
        backgroundTheme = layer.backgroundTheme,
        tileDelay = layer.tileDelay,
        concurrency = layer.concurrency,
        maximumTileSubstitutionDifference =
            layer.maximumTileSubstitutionDifference,
        tileOffset = layer.tileOffset,
        layerMode = layer.layerMode,
        maximumZoom = layer.maximumZoom,
        cacheFolder = layer.cacheFolder,
        tileUpdateTransformer = layer.tileUpdateTransformer,
        tileFocus = layer.tileFocus,
        tileFocusAt = layer.tileFocusAt,
        sharpTileRadius = layer.sharpTileRadius,
        prewarmZoomOutLevels = layer.prewarmZoomOutLevels;

  bool hasRenderDifferences(VectorTileLayerOptions other) =>
      other.theme.id != theme.id ||
      other.theme.version != theme.version ||
      other.sprites != sprites ||
      other.showTileDebugInfo != showTileDebugInfo ||
      other.backgroundTheme?.id != backgroundTheme?.id ||
      other.backgroundTheme?.version != backgroundTheme?.version ||
      other.tileOffset != tileOffset ||
      other.layerMode != layerMode ||
      other.maximumZoom != maximumZoom;
}
