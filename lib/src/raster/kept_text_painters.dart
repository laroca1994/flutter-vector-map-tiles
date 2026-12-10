import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:vector_tile_renderer/vector_tile_renderer.dart';

/// **The laid out text of the labels, kept from one raster tile to the
/// next.** Each tile used to lay out every one of its labels again: three
/// quarters of drawing a tile on the UI side was the street names along
/// their lines, and more than half of that the paragraph layout (measured
/// zooming out on a low-end phone, where a tile at z16 took 7.5 ms). But the
/// same name at the same size is drawn over and over: a street crosses many
/// tiles, a tile is drawn soft and then sharp, again for each 45° step of the
/// labels, and again whenever it was dropped unstored.
///
/// A laid out [TextPainter] can be painted any number of times, so they are
/// kept by text and style, the least recently used leaving past [maxSize].
/// One that leaves is not disposed: the tile being drawn may still paint it,
/// so its paragraph is freed when nothing holds it any more.
class KeptTextPainters extends TextPainterProvider {
  KeptTextPainters({this.maxSize = 2000});

  /// How many are kept. A street name is a few KB laid out.
  final int maxSize;

  final _painters = <_Label, TextPainter>{};

  /// How many labels were found laid out, and how many had to be.
  int hits = 0;
  int misses = 0;

  @override
  TextPainter provide(StyledSymbol symbol) {
    final label = _Label(symbol);
    final kept = _painters.remove(label);
    if (kept != null) {
      _painters[label] = kept;
      hits++;
      return kept;
    }
    misses++;
    final painter = const DefaultTextPainterProvider().provide(symbol);
    _painters[label] = painter;
    if (_painters.length > maxSize) {
      _painters.remove(_painters.keys.first);
    }
    return painter;
  }
}

/// A [StyledSymbol] and its halo: the symbol's own equality leaves the
/// shadows out, and two labels that differ only in them are laid out the
/// same but painted differently.
class _Label {
  _Label(this.symbol) : shadows = symbol.style.textStyle.shadows;

  final StyledSymbol symbol;
  final List<Shadow>? shadows;

  @override
  bool operator ==(Object other) =>
      other is _Label &&
      symbol == other.symbol &&
      listEquals(shadows, other.shadows);

  @override
  int get hashCode => symbol.hashCode;
}
