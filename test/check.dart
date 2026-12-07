// Dependency-free check: dart run test/check.dart
import 'dart:typed_data';

import 'package:darttf/svg.dart';
import 'package:darttf/ttf.dart';

void main() {
  // A 24x24 square, inset 2 units, drawn with a relative cubic side.
  final glyph = glyphFromSvg(
    '<svg viewBox="0 0 24 24"><path d="M2 2H22V22c-5 0-15 0-20 0Z"/></svg>',
  );
  _expect(glyph.advance == 1000, 'advance ${glyph.advance}');
  final pts = glyph.contours.single;
  final xs = pts.map((p) => p.x), ys = pts.map((p) => p.y);
  _expect(xs.reduce(_min) == 83 && xs.reduce(_max) == 917, 'x range $xs');
  _expect(ys.reduce(_min) == -67 && ys.reduce(_max) == 767, 'y range $ys');

  final font = ByteData.sublistView(buildTtf('Check', {0xe800: glyph}));
  _expect(font.getUint32(0) == 0x00010000, 'sfnt version');
  _expect(font.getUint16(4) == 10, 'table count');
  var sum = 0;
  for (var i = 0; i < font.lengthInBytes; i += 4) {
    sum = (sum + font.getUint32(i)) & 0xFFFFFFFF;
  }
  _expect(sum == 0xB1B0AFBA, 'whole-font checksum ${sum.toRadixString(16)}');
  print('ok');
}

int _min(int a, int b) => a < b ? a : b;
int _max(int a, int b) => a > b ? a : b;

void _expect(bool ok, String what) {
  if (!ok) throw StateError('check failed: $what');
}
