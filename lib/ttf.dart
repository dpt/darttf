/// Writes TrueType fonts from glyph outlines. Pure Dart, no dependencies.
///
/// Glyphs use quadratic outlines in font units: [unitsPerEm] per em, with the
/// baseline at y = 0, [ascent] above it and [descent] below.
library;

import 'dart:math';
import 'dart:typed_data';

const unitsPerEm = 1000;
const ascent = 850;
const descent = -150;

/// A point on a glyph outline, in font units. Off-curve points are quadratic
/// Bezier control points.
typedef GlyphPoint = ({int x, int y, bool onCurve});

/// A simple (non-composite) glyph.
class Glyph {
  const Glyph(this.advance, this.contours);

  /// Horizontal advance width, in font units.
  final int advance;

  /// Closed contours. Fill uses the non-zero winding rule.
  final List<List<GlyphPoint>> contours;
}

/// Builds a TTF with one glyph per Basic Multilingual Plane codepoint in
/// [glyphs], named [family].
Uint8List buildTtf(String family, Map<int, Glyph> glyphs) {
  final codes = glyphs.keys.toList()..sort();
  if (codes.isEmpty || codes.first < 0 || codes.last >= 0xFFFF) {
    throw ArgumentError('Need at least one codepoint, all below 0xFFFF');
  }
  return _font(family, [for (final c in codes) glyphs[c]!], codes);
}

class _Bytes {
  final b = BytesBuilder();
  void u8(int v) => b.addByte(v & 0xff);
  void u16(int v) => b
    ..addByte((v >> 8) & 0xff)
    ..addByte(v & 0xff);
  void u32(int v) => this
    ..u16(v >> 16)
    ..u16(v);
  void str(String s) => s.codeUnits.forEach(u8);
  int get length => b.length;
  Uint8List get bytes => b.toBytes();
}

Uint8List _font(String family, List<Glyph> icons, List<int> codes) {
  // Glyph 0 is .notdef, left empty.
  final glyphs = [const Glyph(unitsPerEm, []), ...icons];
  final glyf = _Bytes();
  final loca = <int>[];
  final bboxes = <(int, int, int, int)>[];
  var maxPoints = 0, maxContours = 0;

  for (final g in glyphs) {
    loca.add(glyf.length);
    final pts = g.contours.expand((c) => c).toList();
    if (pts.isEmpty) {
      bboxes.add((0, 0, 0, 0));
      continue;
    }
    final xs = pts.map((p) => p.x), ys = pts.map((p) => p.y);
    final box = (
      xs.reduce(min),
      ys.reduce(min),
      xs.reduce(max),
      ys.reduce(max),
    );
    bboxes.add(box);
    maxPoints = max(maxPoints, pts.length);
    maxContours = max(maxContours, g.contours.length);

    glyf
      ..u16(g.contours.length)
      ..u16(box.$1)
      ..u16(box.$2)
      ..u16(box.$3)
      ..u16(box.$4);
    var end = -1;
    for (final c in g.contours) {
      glyf.u16(end += c.length);
    }
    glyf.u16(0); // No instructions.

    // Flags: 1 on-curve, 2/4 x/y is one byte, 16/32 x/y same-or-positive.
    final flags = <int>[], xb = _Bytes(), yb = _Bytes();
    var px = 0, py = 0;
    for (final (:x, :y, :onCurve) in pts) {
      var f = onCurve ? 1 : 0;
      f |= _delta(x - px, xb, 0x02, 0x10);
      f |= _delta(y - py, yb, 0x04, 0x20);
      flags.add(f);
      px = x;
      py = y;
    }
    flags.forEach(glyf.u8);
    glyf.b
      ..add(xb.bytes)
      ..add(yb.bytes);
    while (glyf.length % 4 != 0) {
      glyf.u8(0);
    }
  }
  loca.add(glyf.length);

  final xMin = bboxes.skip(1).map((b) => b.$1).fold(0, min);
  final yMin = bboxes.skip(1).map((b) => b.$2).fold(0, min);
  final xMax = bboxes.skip(1).map((b) => b.$3).fold(0, max);
  final yMax = bboxes.skip(1).map((b) => b.$4).fold(0, max);
  final advanceMax = glyphs.map((g) => g.advance).reduce(max);
  final n = glyphs.length;

  final head = _Bytes()
    ..u32(0x00010000)
    ..u32(0x00010000) // fontRevision 1.0
    ..u32(0) // checkSumAdjustment, patched below
    ..u32(0x5F0F3CF5)
    ..u16(0x000B)
    ..u16(unitsPerEm)
    ..u32(0)
    ..u32(0) // created: fixed so builds are reproducible
    ..u32(0)
    ..u32(0) // modified
    ..u16(xMin)
    ..u16(yMin)
    ..u16(xMax)
    ..u16(yMax)
    ..u16(0) // macStyle
    ..u16(8) // lowestRecPPEM
    ..u16(2) // fontDirectionHint
    ..u16(1) // indexToLocFormat: long
    ..u16(0);

  final hhea = _Bytes()
    ..u32(0x00010000)
    ..u16(ascent)
    ..u16(descent)
    ..u16(0)
    ..u16(advanceMax)
    ..u16(min(0, xMin))
    ..u16(0) // minRightSideBearing: unused by renderers
    ..u16(xMax)
    ..u16(1) // caretSlopeRise
    ..u16(0)
    ..u16(0);
  for (var i = 0; i < 5; i++) {
    hhea.u16(0);
  }
  hhea.u16(n);

  final hmtx = _Bytes();
  for (var i = 0; i < n; i++) {
    hmtx
      ..u16(glyphs[i].advance)
      ..u16(bboxes[i].$1);
  }

  final locaTable = _Bytes();
  loca.forEach(locaTable.u32);

  final maxp = _Bytes()
    ..u32(0x00010000)
    ..u16(n)
    ..u16(maxPoints)
    ..u16(maxContours)
    ..u16(0)
    ..u16(0)
    ..u16(2); // maxZones
  for (var i = 0; i < 8; i++) {
    maxp.u16(0);
  }

  // cmap: format 4, one segment per codepoint plus the 0xFFFF terminator.
  final segs = [
    for (var i = 0; i < codes.length; i++) (codes[i], i + 1),
    (0xFFFF, 0),
  ];
  final segPow = 1 << (log(segs.length) / ln2).floor();
  final sub = _Bytes()
    ..u16(4)
    ..u16(16 + segs.length * 8)
    ..u16(0)
    ..u16(segs.length * 2)
    ..u16(segPow * 2)
    ..u16((log(segPow) / ln2).round())
    ..u16(segs.length * 2 - segPow * 2);
  for (final s in segs) {
    sub.u16(s.$1);
  }
  sub.u16(0);
  for (final s in segs) {
    sub.u16(s.$1);
  }
  for (final s in segs) {
    sub.u16(s.$1 == 0xFFFF ? 1 : s.$2 - s.$1);
  }
  for (final _ in segs) {
    sub.u16(0);
  }
  final cmap = _Bytes()
    ..u16(0)
    ..u16(2)
    ..u16(0) // Unicode BMP, for Apple
    ..u16(3)
    ..u32(20)
    ..u16(3) // Windows Unicode BMP
    ..u16(1)
    ..u32(20);
  cmap.b.add(sub.bytes);

  final os2 = _Bytes()
    ..u16(1)
    ..u16(advanceMax)
    ..u16(400) // weight
    ..u16(5) // width
    ..u16(0); // fsType: installable
  for (final v in [650, 600, 0, 75, 650, 600, 0, 350, 50, 259, 0]) {
    os2.u16(v); // Sub/superscript and strikeout metrics, sFamilyClass.
  }
  for (var i = 0; i < 10; i++) {
    os2.u8(0); // panose
  }
  os2
    ..u32(0)
    ..u32(1 << 28) // Private Use Area
    ..u32(0)
    ..u32(0)
    ..str('PfEd')
    ..u16(0x40) // REGULAR
    ..u16(codes.reduce(min))
    ..u16(codes.reduce(max))
    ..u16(ascent)
    ..u16(descent)
    ..u16(0)
    ..u16(max(ascent, yMax))
    ..u16(max(-descent, -yMin))
    ..u32(1)
    ..u32(0);

  final strings = {
    1: family,
    2: 'Regular',
    3: family,
    4: family,
    5: 'Version 1.0',
    6: family,
  };
  final nameData = _Bytes();
  final name = _Bytes()
    ..u16(0)
    ..u16(strings.length)
    ..u16(6 + 12 * strings.length);
  strings.forEach((id, s) {
    name
      ..u16(3)
      ..u16(1)
      ..u16(0x409)
      ..u16(id)
      ..u16(s.length * 2)
      ..u16(nameData.length);
    s.codeUnits.forEach(nameData.u16);
  });
  name.b.add(nameData.bytes);

  final post = _Bytes()
    ..u32(0x00030000) // No glyph names.
    ..u32(0)
    ..u16(-75)
    ..u16(50);
  for (var i = 0; i < 5; i++) {
    post.u32(0);
  }

  final tables = {
    'OS/2': os2.bytes,
    'cmap': cmap.bytes,
    'glyf': glyf.bytes,
    'head': head.bytes,
    'hhea': hhea.bytes,
    'hmtx': hmtx.bytes,
    'loca': locaTable.bytes,
    'maxp': maxp.bytes,
    'name': name.bytes,
    'post': post.bytes,
  }; // Sorted by tag, as the spec requires.

  final out = _Bytes();
  final count = tables.length;
  final pow2 = 1 << (log(count) / ln2).floor();
  out
    ..u32(0x00010000)
    ..u16(count)
    ..u16(pow2 * 16)
    ..u16((log(pow2) / ln2).round())
    ..u16(count * 16 - pow2 * 16);
  var offset = 12 + 16 * count;
  var headOffset = 0;
  for (final MapEntry(key: tag, value: data) in tables.entries) {
    if (tag == 'head') headOffset = offset;
    out
      ..str(tag)
      ..u32(_checksum(data))
      ..u32(offset)
      ..u32(data.length);
    offset += (data.length + 3) & ~3;
  }
  for (final data in tables.values) {
    out.b.add(data);
    while (out.length % 4 != 0) {
      out.u8(0);
    }
  }
  final bytes = out.bytes;
  final adjust = (0xB1B0AFBA - _checksum(bytes)) & 0xFFFFFFFF;
  for (var i = 0; i < 4; i++) {
    bytes[headOffset + 8 + i] = (adjust >> (24 - 8 * i)) & 0xff;
  }
  return bytes;
}

/// Writes a coordinate delta; returns the flag bits that describe it.
int _delta(int d, _Bytes into, int short, int same) {
  if (d == 0) return same;
  if (d.abs() < 256) {
    into.u8(d.abs());
    return short | (d > 0 ? same : 0);
  }
  into.u16(d);
  return 0;
}

int _checksum(List<int> data) {
  var sum = 0;
  for (var i = 0; i < data.length; i += 4) {
    for (var j = 0; j < 4; j++) {
      sum += (i + j < data.length ? data[i + j] : 0) << (24 - 8 * j);
    }
    sum &= 0xFFFFFFFF;
  }
  return sum;
}
