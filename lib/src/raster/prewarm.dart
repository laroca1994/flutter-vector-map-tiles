import 'dart:async';
import 'dart:math';

import 'package:flutter/scheduler.dart';

import '../tile_identity.dart';
import 'tile_priority.dart';

/// The tiles flutter_map holds at one zoom, as a box: [minX] to [maxX] and
/// [minY] to [maxY], both ends included.
typedef TileBox = ({int minX, int minY, int maxX, int maxY});

/// **The tiles to draw ahead for zooming out from [box] at [z]**: every one
/// of `z - 1`, then every one of `z - 2`, down to [levels] levels and never
/// under zoom 1. Each level covers [box] made twice as large per level
/// around its centre, which at that level is as many tiles across as [box]
/// is at [z]; within a level, the nearest to the focus ([distance]) first.
List<TileIdentity> prewarmTiles(TileBox box, int z, int levels,
    double Function(int x, int y, int z) distance) {
  final tiles = <TileIdentity>[];
  final width = box.maxX - box.minX + 1;
  final height = box.maxY - box.minY + 1;
  final centreX = (box.minX + box.maxX + 1) / 2;
  final centreY = (box.minY + box.maxY + 1) / 2;
  for (var level = 1; level <= levels && z - level >= 1; level++) {
    final to = z - level;
    final shrink = 1 << level;
    final last = (1 << to) - 1;
    final x0 = max(0, (centreX / shrink - width / 2).floor());
    final x1 = min(last, (centreX / shrink + width / 2).ceil() - 1);
    final y0 = max(0, (centreY / shrink - height / 2).floor());
    final y1 = min(last, (centreY / shrink + height / 2).ceil() - 1);
    final ranked = <(TileIdentity, double)>[
      for (var x = x0; x <= x1; x++)
        for (var y = y0; y <= y1; y++)
          (TileIdentity(to, x, y), distance(x, y, to)),
    ]..sort((a, b) => a.$2.compareTo(b.$2));
    tiles.addAll(ranked.map((t) => t.$1));
  }
  return tiles;
}

/// **Draws and stores, with the map quiet, the tiles that zooming out will
/// ask for.** Zooming out cold, the couple of hundred tiles of the new level
/// are drawn in the middle of the gesture, 6–7 ms of the UI thread and 23 ms
/// of raster each, 18 a second: 40 % of the frames took over 33 ms on a
/// low-end phone. With those tiles stored the same gesture took 12–18 %, and
/// on a trip the phone sits still for minutes.
///
/// So while [quiet] —no hand on the map and the camera still, see
/// [prewarmQuiet]—, one at a time, it draws the [TileFocus.prewarmLevels]
/// levels under the zoom flutter_map is asking for (see [prewarmTiles]),
/// sharp or soft as flutter_map would ask for them, skipping the stored ones
/// without decoding them. The moment the map is no longer quiet it starts no
/// other; once quiet again it goes on where it was, or plans again if the
/// zoom, the label step or the box changed. A tile that fails is skipped
/// for this pass.
class Prewarm {
  Prewarm(
      {required this.focus,
      required this.quiet,
      required this.stored,
      required this.draw,
      this.every = const Duration(milliseconds: 300),
      this.quietCheckEvery = const Duration(milliseconds: 250),
      Future<void> Function()? slot,
      this.onCount})
      : _slot = slot ?? _afterFrame;

  final TileFocus focus;

  /// Whether the map is quiet enough to draw a tile no one asked for.
  final bool Function() quiet;

  /// Whether the tile is stored already: sharp, or for a soft one either.
  final Future<bool> Function(TileIdentity tile, int upStep, bool sharp) stored;

  /// Draws the tile and stores it, done once it is stored.
  final Future<void> Function(
      TileIdentity tile, double tileSize, int upStep, bool sharp) draw;

  /// At most one tile drawn this often. 300 ms and not 150: at 150 the map
  /// at rest went from 0.2 % to 2.4 % of frames over 33 ms on a low-end
  /// phone, one tile drawn ahead in four or five landing on a frame.
  final Duration every;

  /// How often it looks whether the map is quiet again.
  final Duration quietCheckEvery;

  /// Waits for the moment to start drawing a tile: see [_afterFrame].
  final Future<void> Function() _slot;

  /// `pre_dibujada`, `pre_estaba` or `pre_corte`, for the probe.
  final void Function(String name)? onCount;

  int? _z;
  double _tileSize = 256;
  int _upStep = 0;
  final _held = <(int, int, bool Function())>[];
  var _pruneAt = 256;

  List<TileIdentity> _plan = const [];
  Object? _plannedFor;
  var _next = 0;

  /// The tiles this pass already went through —stored, drawn or failed—, so
  /// that a new plan for a moved box does not try them again. A pass ends
  /// when the zoom, the label step, the tile size or the levels change.
  final _seen = <TileIdentity>{};
  Object? _pass;
  var _running = false;

  /// Whether a tile was asked for since the plan was last checked.
  var _changed = false;
  Stopwatch? _sinceDrawn;

  /// Told of every tile flutter_map asks for. The box is that of the ones it
  /// still holds at that zoom and label step: [cancelled] once it let go.
  void asked(int x, int y, int z, double tileSize, int upStep,
      bool Function() cancelled) {
    if (focus.prewarmLevels <= 0) {
      _held.clear();
      return;
    }
    if (z != _z || tileSize != _tileSize || upStep != _upStep) {
      _held.clear();
      _z = z;
      _tileSize = tileSize;
      _upStep = upStep;
    }
    _held.add((x, y, cancelled));
    // With the map never quiet the box is not looked at, so the tiles let go
    // of leave here too, every time the list doubles.
    if (_held.length >= _pruneAt) {
      _held.removeWhere((t) => t.$3());
      _pruneAt = max(256, 2 * _held.length);
    }
    _changed = true;
    if (!_running) {
      unawaited(_run());
    }
  }

  TileBox? _box() {
    _held.removeWhere((t) => t.$3());
    if (_held.isEmpty) {
      return null;
    }
    var minX = _held[0].$1, maxX = minX;
    var minY = _held[0].$2, maxY = minY;
    for (final (x, y, _) in _held) {
      minX = min(minX, x);
      maxX = max(maxX, x);
      minY = min(minY, y);
      maxY = max(maxY, y);
    }
    return (minX: minX, minY: minY, maxX: maxX, maxY: maxY);
  }

  Future<void> _run() async {
    _running = true;
    var cut = false;
    try {
      while (focus.prewarmLevels > 0) {
        if (!quiet()) {
          final left = _next < _plan.length;
          // Nothing to go on with and nothing new: the next tile asked for
          // starts it again.
          if (!left && !_changed) {
            return;
          }
          if (!cut && left) {
            onCount?.call('pre_corte');
            cut = true;
          }
          await Future<void>.delayed(quietCheckEvery);
          continue;
        }
        cut = false;
        _changed = false;
        final z = _z;
        final box = _box();
        if (z == null || box == null) {
          return;
        }
        final levels = focus.prewarmLevels;
        final key = (z, _tileSize, _upStep, levels, box);
        if (key != _plannedFor) {
          _plannedFor = key;
          final pass = (z, _tileSize, _upStep, levels);
          if (pass != _pass) {
            _pass = pass;
            _seen.clear();
          }
          _plan = [
            for (final tile in prewarmTiles(box, z, levels,
                (x, y, z) => focus.distanceTo(x, y, z, _tileSize)))
              if (!_seen.contains(tile)) tile,
          ];
          _next = 0;
        }
        if (_next >= _plan.length) {
          return;
        }
        final tile = _plan[_next];
        final sharp = focus.isSharp(tile.x, tile.y, tile.z, _tileSize);
        final upStep = _upStep;
        try {
          if (await stored(tile, upStep, sharp)) {
            _next++;
            _seen.add(tile);
            onCount?.call('pre_estaba');
            continue;
          }
        } catch (_) {
          _next++;
          _seen.add(tile);
          continue;
        }
        final wait = every - (_sinceDrawn?.elapsed ?? every);
        if (wait > Duration.zero) {
          await Future<void>.delayed(wait);
        }
        await _slot();
        // Waiting, the map may have moved: the tile is still the next one.
        if (!quiet() || _plannedFor != key) {
          continue;
        }
        _next++;
        _seen.add(tile);
        (_sinceDrawn ??= Stopwatch()..start()).reset();
        try {
          await draw(tile, _tileSize, upStep, sharp);
          onCount?.call('pre_dibujada');
        } catch (_) {
          // Without the network, or any other failure: the next one.
        }
      }
    } finally {
      _running = false;
    }
  }
}

/// **Whether the map is quiet enough to draw ahead**: no hand moved it in
/// the last [prewarmUntouchedFor] ([TileFocus.touchedWithin]), the camera
/// has not moved in the last [cameraStillFor] ([TileFocus.movedWithin], the
/// loader's own signal for storing with the map quiet), no job flutter_map
/// asked for is waiting or running ([outstanding]) and nothing is being
/// stored ([storesIdle]).
///
/// It looks at the camera because each tile drawn ahead costs a slow frame
/// when frames are going out, and with the camera following the person
/// they are. On a low-end phone, 11 minutes on board with a recorded fleet,
/// drawing ahead without looking at the camera drew some 1,450 tiles, three
/// a second the whole trip, and never caught up: the box moves with the bus
/// and every change of label step starts the pass again. Frames over 33 ms
/// went from 4.0–4.3 % to 8.2–8.9 % on board, and from 11–13 % to 24–26 %
/// waiting at the stop. With the map still there are no frames to spoil.
bool prewarmQuiet(TileFocus focus,
        {required int outstanding,
        required bool storesIdle,
        required Duration cameraStillFor}) =>
    !focus.touchedWithin(prewarmUntouchedFor) &&
    !focus.movedWithin(cameraStillFor) &&
    outstanding == 0 &&
    storesIdle;

/// How long after a hand moved the map drawing ahead still waits: a pause
/// between two drags is not the map being quiet.
const prewarmUntouchedFor = Duration(seconds: 1);

/// **Right after a frame**, or after [_noFrameAfter] when none comes. A post
/// frame callback and not `scheduleTask`: a task runs at any turn of the
/// event loop, maybe just before the next frame is due, while right after a
/// frame the whole budget until the next is ahead. It does not ask for a
/// frame; with the screen still and no frame coming, the timer goes on.
Future<void> _afterFrame() {
  final done = Completer<void>();
  void go([_]) {
    if (!done.isCompleted) done.complete();
  }

  SchedulerBinding.instance.addPostFrameCallback(go);
  Timer(_noFrameAfter, go);
  return done.future;
}

const _noFrameAfter = Duration(milliseconds: 100);
