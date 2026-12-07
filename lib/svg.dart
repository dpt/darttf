/// Converts SVG icons into TrueType [Glyph]s.
///
/// SVGs must be filled outlines (no strokes) built from <path> elements without
/// transforms or arcs. The viewBox height is scaled to [unitsPerEm], with its
/// top at [ascent], as Fontello does.
library;

import 'dart:math';

import 'package:darttf/ttf.dart';

const _tolerance = 0.3; // Max cubic-to-quadratic error, in font units.

class _Pt {
  _Pt(this.x, this.y, {this.on = true});
  final double x, y;
  final bool on;
  _Pt operator +(_Pt o) => _Pt(x + o.x, y + o.y);
  _Pt operator -(_Pt o) => _Pt(x - o.x, y - o.y);
  _Pt operator *(double s) => _Pt(x * s, y * s);
  double get length => sqrt(x * x + y * y);
}

/// Converts an SVG document to a glyph. Throws [FormatException] for SVGs
/// that use unsupported features.
Glyph glyphFromSvg(String svg) {
  final vb = RegExp(r'viewBox="([^"]+)"').firstMatch(svg);
  if (vb == null) throw FormatException('SVG has no viewBox');
  if (RegExp(r'stroke=|transform=|<(circle|rect|ellipse|line|poly)')
      .hasMatch(svg)) {
    throw FormatException(
      'Only filled <path>s without transforms are supported; '
      'outline strokes and flatten shapes in the design tool first',
    );
  }
  final box = vb.group(1)!.trim().split(RegExp(r'[\s,]+')).map(double.parse);
  final [minX, minY, width, height] = box.toList();
  final scale = unitsPerEm / height;
  _Pt map(double x, double y) =>
      _Pt((x - minX) * scale, ascent - (y - minY) * scale);

  final contours = <List<_Pt>>[];
  for (final m in RegExp(r'<path[^>]*\sd="([^"]*)"').allMatches(svg)) {
    contours.addAll(_parsePath(m.group(1)!, map));
  }
  return Glyph((width * scale).round(), [for (final c in contours) _round(c)]);
}

/// Parses SVG path data into TrueType contours (on-curve points plus
/// quadratic off-curve points) mapped to font units by [map].
List<List<_Pt>> _parsePath(String d, _Pt Function(double, double) map) {
  final tokens = RegExp(r'[A-Za-z]|[-+]?(?:\d+\.?\d*|\.\d+)(?:[eE][-+]?\d+)?')
      .allMatches(d)
      .map((m) => m.group(0)!)
      .toList();
  final contours = <List<_Pt>>[];
  var contour = <_Pt>[];
  var i = 0;
  var cmd = '';
  var x = 0.0, y = 0.0, startX = 0.0, startY = 0.0;
  var ctrlX = 0.0, ctrlY = 0.0; // Reflected control point for S/T.
  var lastCmd = '';

  bool isNum(int j) =>
      j < tokens.length && !RegExp('[A-Za-z]').hasMatch(tokens[j]);
  double n() => double.parse(tokens[i++]);
  void close() {
    if (contour.length > 2) contours.add(contour);
    contour = [];
  }

  void cubic(double x1, double y1, double x2, double y2, double ex, double ey) {
    final p = [map(x, y), map(x1, y1), map(x2, y2), map(ex, ey)];
    contour.addAll(_cubicToQuads(p[0], p[1], p[2], p[3]));
    ctrlX = 2 * ex - x2;
    ctrlY = 2 * ey - y2;
    x = ex;
    y = ey;
  }

  void quad(double x1, double y1, double ex, double ey) {
    contour
      ..add(_offCurve(map(x1, y1)))
      ..add(map(ex, ey));
    ctrlX = 2 * ex - x1;
    ctrlY = 2 * ey - y1;
    x = ex;
    y = ey;
  }

  void line(double ex, double ey) {
    contour.add(map(ex, ey));
    x = ex;
    y = ey;
  }

  while (i < tokens.length) {
    if (!isNum(i)) {
      cmd = tokens[i++];
    } else if (cmd == 'M') {
      cmd = 'L'; // Extra coordinate pairs after M are line-tos.
    } else if (cmd == 'm') {
      cmd = 'l';
    }
    final rel = cmd == cmd.toLowerCase();
    final ox = rel ? x : 0.0, oy = rel ? y : 0.0;
    final upper = cmd.toUpperCase();
    // A segment after Z with no M starts a new contour at the old start.
    if (contour.isEmpty && upper != 'M' && upper != 'Z') {
      contour.add(map(x, y));
    }
    switch (upper) {
      case 'M':
        close();
        x = startX = ox + n();
        y = startY = oy + n();
        contour.add(map(x, y));
      case 'L':
        line(ox + n(), oy + n());
      case 'H':
        line(ox + n(), y);
      case 'V':
        line(x, oy + n());
      case 'C':
        cubic(ox + n(), oy + n(), ox + n(), oy + n(), ox + n(), oy + n());
      case 'S':
        final cx = 'CS'.contains(lastCmd) ? ctrlX : x;
        final cy = 'CS'.contains(lastCmd) ? ctrlY : y;
        cubic(cx, cy, ox + n(), oy + n(), ox + n(), oy + n());
      case 'Q':
        quad(ox + n(), oy + n(), ox + n(), oy + n());
      case 'T':
        final cx = 'QT'.contains(lastCmd) ? ctrlX : x;
        final cy = 'QT'.contains(lastCmd) ? ctrlY : y;
        quad(cx, cy, ox + n(), oy + n());
      case 'Z':
        close();
        x = startX;
        y = startY;
      default:
        // ponytail: no arc (A) support; none of our icons use it. Convert
        // arcs to curves in the design tool, or add arc-to-cubic here.
        throw FormatException('Unsupported path command "$cmd"');
    }
    lastCmd = upper;
  }
  close();
  return contours;
}

_Pt _offCurve(_Pt p) => _Pt(p.x, p.y, on: false);

/// Splits a cubic into enough quadratics to stay within [_tolerance].
/// Returns the points after [p0]: off, on, off, on, ...
List<_Pt> _cubicToQuads(_Pt p0, _Pt p1, _Pt p2, _Pt p3) {
  final d = (p3 - p2 * 3 + p1 * 3 - p0).length;
  final count = max(1, (pow(sqrt(3) / 36 * d / _tolerance, 1 / 3)).ceil());
  _Pt at(double t) {
    final u = 1 - t;
    return p0 * (u * u * u) +
        p1 * (3 * u * u * t) +
        p2 * (3 * u * t * t) +
        p3 * (t * t * t);
  }

  _Pt slope(double t) {
    final u = 1 - t;
    return (p1 - p0) * (3 * u * u) +
        (p2 - p1) * (6 * u * t) +
        (p3 - p2) * (3 * t * t);
  }

  final out = <_Pt>[];
  for (var k = 0; k < count; k++) {
    final t0 = k / count, t1 = (k + 1) / count, dt = t1 - t0;
    final a = at(t0), b = at(t1);
    final c1 = a + slope(t0) * (dt / 3), c2 = b - slope(t1) * (dt / 3);
    out
      ..add(_offCurve(((c1 + c2) * 3 - a - b) * 0.25))
      ..add(b);
  }
  return out;
}

/// Rounds to integer font units and drops repeated on-curve points, including
/// a closing point that duplicates the start.
List<GlyphPoint> _round(List<_Pt> pts) {
  final out = <GlyphPoint>[];
  for (final p in pts) {
    final GlyphPoint r = (x: p.x.round(), y: p.y.round(), onCurve: p.on);
    if (r.onCurve && out.isNotEmpty && out.last == r) continue;
    out.add(r);
  }
  if (out.length > 1 && out.first == out.last && out.last.onCurve) {
    out.removeLast();
  }
  return out;
}
