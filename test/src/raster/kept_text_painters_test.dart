import 'package:flutter/painting.dart';
import 'package:test/test.dart';
import 'package:vector_map_tiles/src/raster/kept_text_painters.dart';
import 'package:vector_tile_renderer/vector_tile_renderer.dart';

StyledSymbol _symbol(String text,
        {double size = 12, List<Shadow>? shadows}) =>
    StyledSymbol(
        style: SymbolStyle(
            textAlign: TextAlign.center,
            textStyle: TextStyle(fontSize: size, shadows: shadows)),
        text: text);

void main() {
  test('the same label is laid out once', () {
    final painters = KeptTextPainters();
    final first = painters.provide(_symbol('Avenida Italia'));
    final again = painters.provide(_symbol('Avenida Italia'));
    expect(again, same(first));
    expect(first.width, greaterThan(0));
    expect((painters.misses, painters.hits), (1, 1));
  });

  test('another size, another text or another halo is another label', () {
    final painters = KeptTextPainters();
    final first = painters.provide(_symbol('Avenida Italia'));
    expect(painters.provide(_symbol('Avenida Italia', size: 13)),
        isNot(same(first)));
    expect(painters.provide(_symbol('Bulevar Artigas')), isNot(same(first)));
    expect(
        painters.provide(_symbol('Avenida Italia',
            shadows: const [Shadow(blurRadius: 2)])),
        isNot(same(first)));
    expect(painters.misses, 4);
  });

  test('past the limit the least recently used leaves', () {
    final painters = KeptTextPainters(maxSize: 2);
    final a = painters.provide(_symbol('a'));
    painters.provide(_symbol('b'));
    // `a` is used again, so `b` is the one to leave.
    painters.provide(_symbol('a'));
    painters.provide(_symbol('c'));
    expect(painters.provide(_symbol('a')), same(a));
    expect(painters.misses, 3);
    painters.provide(_symbol('b'));
    expect(painters.misses, 4);
  });
}
