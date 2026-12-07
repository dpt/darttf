/// Converts single-colour SVG icons into TrueType [Glyph]s.
///
/// Handles paths, basic shapes, transforms, arcs, fill rules and strokes
/// (caps, joins, miter limit). Strokes are expanded to outlines. The viewBox
/// height is scaled to [unitsPerEm], with its top at [ascent], as Fontello
/// does.
///
/// A glyph has one colour, so an SVG may paint with one colour only, plus
/// white: white drawn over the colour cuts it away, white drawn before any
/// colour is background and dropped.
library;

import 'dart:math';

import 'package:darttf/ttf.dart';

const _tolerance = 0.3; // Max cubic-to-quadratic error, in font units.
const _flatness = 0.5; // Max error flattening curves for strokes, font units.
const _white = '#ffffff';

class _Pt {
  _Pt(this.x, this.y, {this.on = true});
  final double x, y;
  final bool on;
  _Pt operator +(_Pt o) => _Pt(x + o.x, y + o.y);
  _Pt operator -(_Pt o) => _Pt(x - o.x, y - o.y);
  _Pt operator *(double s) => _Pt(x * s, y * s);
  double get length => sqrt(x * x + y * y);
  double cross(_Pt o) => x * o.y - y * o.x;
  double dot(_Pt o) => x * o.x + y * o.y;
  _Pt get normal => _Pt(-y, x);
  _Pt get unit => this * (1 / length);
}

/// 2D affine transform: x' = a x + c y + e, y' = b x + d y + f.
class _Affine {
  const _Affine(this.a, this.b, this.c, this.d, this.e, this.f);
  static const identity = _Affine(1, 0, 0, 1, 0, 0);
  final double a, b, c, d, e, f;
  _Affine operator *(_Affine o) => _Affine(
    a * o.a + c * o.b,
    b * o.a + d * o.b,
    a * o.c + c * o.d,
    b * o.c + d * o.d,
    a * o.e + c * o.f + e,
    b * o.e + d * o.f + f,
  );
  _Pt apply(_Pt p) =>
      _Pt(a * p.x + c * p.y + e, b * p.x + d * p.y + f, on: p.on);
  double get det => a * d - b * c;
}

/// Path segment ending at [end]: a line, a quadratic ([c1] only) or a cubic.
class _Seg {
  _Seg(this.end, [this.c1, this.c2]);
  final _Pt end;
  final _Pt? c1, c2;
}

class _Sub {
  _Sub(this.start);
  final _Pt start;
  final segs = <_Seg>[];
  var closed = false;
}

/// Inherited presentation attributes.
class _Style {
  const _Style({
    this.fill = '#000000',
    this.stroke = 'none',
    this.width = 1,
    this.cap = 'butt',
    this.join = 'miter',
    this.miter = 4,
    this.fillRule = 'nonzero',
    this.ctm = _Affine.identity,
  });
  final String fill, stroke, cap, join, fillRule;
  final double width, miter;
  final _Affine ctm;

  _Style inherit(Map<String, String> a) {
    for (final k in ['opacity', 'fill-opacity', 'stroke-opacity']) {
      if (a[k] != null && double.parse(a[k]!) != 1) {
        throw FormatException('Unsupported $k="${a[k]}"');
      }
    }
    final dash = a['stroke-dasharray'];
    if (dash != null && dash != 'none') {
      throw const FormatException('Unsupported stroke-dasharray');
    }
    if (a['filter'] != null && a['filter'] != 'none') {
      throw const FormatException('Unsupported filter');
    }
    final t = a['transform'];
    return _Style(
      fill: a['fill'] == null ? fill : _colour(a['fill']!),
      stroke: a['stroke'] == null ? stroke : _colour(a['stroke']!),
      width: a['stroke-width'] == null ? width : _len(a['stroke-width']!),
      cap: a['stroke-linecap'] ?? cap,
      join: a['stroke-linejoin'] ?? join,
      miter: a['stroke-miterlimit'] == null
          ? miter
          : double.parse(a['stroke-miterlimit']!),
      fillRule: a['fill-rule'] ?? fillRule,
      ctm: t == null ? ctm : ctm * _transform(t),
    );
  }
}

class _Item {
  _Item(this.colour, this.contours);
  final String colour;
  final List<List<_Pt>> contours;
}

const _skipped = {
  'defs', 'clipPath', 'mask', 'linearGradient', 'radialGradient', 'pattern', //
  'symbol', 'marker', 'filter', 'title', 'desc', 'metadata',
};
const _shapes = {
  'path', 'rect', 'circle', 'ellipse', 'line', 'polyline', 'polygon', //
};

/// Converts an SVG document to a glyph. Throws [FormatException] for SVGs
/// that use unsupported features.
Glyph glyphFromSvg(String svg) {
  svg = svg.replaceAll(
    RegExp(r'<!--.*?-->|<\?.*?\?>|<!.*?>', dotAll: true),
    '',
  );
  final tags = RegExp(
    r'''<(/?)([A-Za-z][\w:.-]*)((?:\s+[\w:.-]+\s*=\s*(?:"[^"]*"|'[^']*'))*)\s*(/?)>''',
  ).allMatches(svg).toList();
  if (tags.isEmpty || tags.first[2] != 'svg') {
    throw const FormatException('Not an SVG');
  }
  final vb = _attrs(tags.first[3]!)['viewBox'];
  if (vb == null) throw const FormatException('SVG has no viewBox');
  final [minX, minY, width, height] = _numbers(vb);
  final scale = unitsPerEm / height;
  // SVG user space to font units, flipping y.
  final toFont = _Affine(
    scale,
    0,
    0,
    -scale,
    -minX * scale,
    ascent + minY * scale, //
  );

  final items = <_Item>[];
  // Bounds of each clip path and mask, and the ids drawing refers to.
  final clips = <String, List<_Pt>>{};
  final clipRefs = <String>{};
  // Each open element: its name, its style, whether it is not drawn, and the
  // clip path or mask it is part of.
  final stack = <(String, _Style, bool, String?)>[];
  for (final tag in tags) {
    final name = tag[2]!;
    if (tag[1] == '/') {
      if (stack.isNotEmpty) stack.removeLast();
      continue;
    }
    final parent = stack.isEmpty ? const _Style() : stack.last.$2;
    final hidden = stack.isNotEmpty && stack.last.$3;
    final a = _attrs(tag[3]!);
    final clip = name == 'clipPath' || name == 'mask'
        ? a['id'] ?? ''
        : stack.isEmpty
        ? null
        : stack.last.$4;
    final skip =
        hidden ||
        _skipped.contains(name) ||
        name.contains(':') ||
        a['display'] == 'none';
    if (!skip && !{'svg', 'g', ..._shapes}.contains(name)) {
      throw FormatException('Unsupported element <$name>');
    }
    final style = skip && clip == null ? parent : parent.inherit(a);
    if (tag[4] != '/') stack.add((name, style, skip, clip));
    if (!skip) {
      for (final k in ['clip-path', 'mask']) {
        final id = RegExp(r'url\(\s*#([^)\s]+)').firstMatch(a[k] ?? '');
        if (id != null) clipRefs.add(id[1]!);
      }
      if (_shapes.contains(name)) {
        items.addAll(_draw(_subpaths(name, a), style, toFont));
      }
    } else if (clip != null && _shapes.contains(name)) {
      final m = toFont * style.ctm;
      clips
          .putIfAbsent(clip, () => [])
          .addAll(
            [
              for (final sub in _subpaths(name, a)) ...[
                sub.start,
                for (final s in sub.segs) ...[s.end, ?s.c1, ?s.c2],
              ],
            ].map(m.apply),
          );
    }
  }

  // ponytail: clip paths and masks must leave the whole icon showing, so they
  // can be ignored. Use their bounds, not their shapes.
  final inkPts = [
    for (final i in items)
      for (final c in i.contours) ...c,
  ];
  for (final id in clipRefs) {
    final box = clips[id] ?? [];
    bool covers(double Function(_Pt) f) =>
        box.isNotEmpty &&
        inkPts.isNotEmpty &&
        box.map(f).reduce(min) <= inkPts.map(f).reduce(min) + 1 &&
        box.map(f).reduce(max) >= inkPts.map(f).reduce(max) - 1;
    if (!covers((p) => p.x) || !covers((p) => p.y)) {
      throw FormatException('Clip path or mask "#$id" hides part of the icon');
    }
  }

  // One colour, plus optional white.
  final colours = {for (final i in items) i.colour};
  final ink = colours.length == 1
      ? colours.single
      : colours.length == 2 && colours.contains(_white)
      ? colours.firstWhere((c) => c != _white)
      : throw FormatException('More than one colour: ${colours.join(' ')}');
  final contours = <List<GlyphPoint>>[];
  final inked = <List<_Pt>>[];
  for (final item in items) {
    if (item.colour == ink) {
      inked.addAll(item.contours);
    } else if (inked.isEmpty) {
      continue; // White background.
    } else if (item.contours.any(
      (c) => c.where((p) => _winding(p, inked) == 0).length * 2 > c.length,
    )) {
      // A reversed contour cuts ink away, but adds ink where there is none.
      throw const FormatException('White drawn outside the colour');
    }
    for (final c in item.contours) {
      final r = _round(item.colour == ink ? c : c.reversed.toList());
      if (r.length > 2) contours.add(r);
    }
  }
  return Glyph((width * scale).round(), contours);
}

/// Outlines of a shape's fill and stroke, in font units, wound clockwise
/// where they add ink.
List<_Item> _draw(List<_Sub> subs, _Style s, _Affine toFont) {
  final m = toFont * s.ctm;
  final out = <_Item>[];
  if (s.fill != 'none') {
    final cs = [
      for (final sub in subs) _fillContour(sub, m.apply),
    ].where((c) => c.length > 2).toList();
    out.add(
      _Item(s.fill, s.fillRule == 'evenodd' ? _byDepth(cs) : _orient(cs)),
    );
  }
  if (s.stroke != 'none' && s.width > 0) {
    final tol = _flatness / sqrt(m.det.abs());
    final cs = <List<_Pt>>[];
    for (final sub in subs) {
      final outline = _strokeOutline(_flatten(sub, tol), sub.closed, s, tol);
      cs.addAll(_orient([for (final c in outline) c.map(m.apply).toList()]));
    }
    out.add(_Item(s.stroke, cs));
  }
  return out;
}

/// Quadratic TrueType contour of a subpath.
List<_Pt> _fillContour(_Sub sub, _Pt Function(_Pt) map) {
  final out = [map(sub.start)];
  var prev = sub.start;
  for (final seg in sub.segs) {
    if (seg.c2 != null) {
      out.addAll(
        _cubicToQuads(map(prev), map(seg.c1!), map(seg.c2!), map(seg.end)),
      );
    } else if (seg.c1 != null) {
      out.addAll([_offCurve(map(seg.c1!)), map(seg.end)]);
    } else {
      out.add(map(seg.end));
    }
    prev = seg.end;
  }
  return out;
}

double _area(List<_Pt> c) {
  var a = 0.0;
  for (var i = 0; i < c.length; i++) {
    a += c[i].cross(c[(i + 1) % c.length]);
  }
  return a / 2;
}

/// Reverses all of [cs] if the largest is not clockwise (font units, y up).
List<List<_Pt>> _orient(List<List<_Pt>> cs) {
  if (cs.isEmpty) return cs;
  final big = cs.reduce((a, b) => _area(a).abs() >= _area(b).abs() ? a : b);
  return _area(big) <= 0 ? cs : [for (final c in cs) c.reversed.toList()];
}

/// Winds each contour clockwise when an even number of others contain it,
/// so even-odd fills survive the non-zero rule.
List<List<_Pt>> _byDepth(List<List<_Pt>> cs) => [
  for (final c in cs)
    cs.where((o) => o != c && _inside(c.first, o)).length.isEven ==
            (_area(c) <= 0)
        ? c
        : c.reversed.toList(),
];

/// Non-zero winding number of [cs] around [p].
int _winding(_Pt p, List<List<_Pt>> cs) {
  var w = 0;
  for (final poly in cs) {
    for (var i = 0, j = poly.length - 1; i < poly.length; j = i++) {
      final a = poly[j], b = poly[i];
      if ((a.y > p.y) != (b.y > p.y) &&
          p.x < (b.x - a.x) * (p.y - a.y) / (b.y - a.y) + a.x) {
        w += b.y > a.y ? 1 : -1;
      }
    }
  }
  return w;
}

bool _inside(_Pt p, List<_Pt> poly) {
  var inside = false;
  for (var i = 0, j = poly.length - 1; i < poly.length; j = i++) {
    final a = poly[i], b = poly[j];
    if ((a.y > p.y) != (b.y > p.y) &&
        p.x < (b.x - a.x) * (p.y - a.y) / (b.y - a.y) + a.x) {
      inside = !inside;
    }
  }
  return inside;
}

/// The subpath as a polyline, curves split to within [tol]. Repeated points
/// and a closing point equal to the start are dropped.
List<_Pt> _flatten(_Sub sub, double tol) {
  final eps = tol * 1e-3;
  final pts = [sub.start];
  void add(_Pt p) {
    if ((p - pts.last).length > eps) pts.add(p);
  }

  var p0 = sub.start;
  for (final seg in sub.segs) {
    final p3 = seg.end;
    if (seg.c1 == null) {
      add(p3);
    } else {
      // A quadratic is raised to a cubic.
      final p1 = seg.c2 == null ? p0 + (seg.c1! - p0) * (2 / 3) : seg.c1!;
      final p2 = seg.c2 ?? p3 + (seg.c1! - p3) * (2 / 3);
      final dd = max((p0 - p1 * 2 + p2).length, (p1 - p2 * 2 + p3).length);
      final n = max(1, sqrt(0.75 * dd / tol).ceil());
      for (var k = 1; k <= n; k++) {
        final t = k / n, u = 1 - t;
        add(
          p0 * (u * u * u) +
              p1 * (3 * u * u * t) +
              p2 * (3 * u * t * t) +
              p3 * (t * t * t),
        );
      }
    }
    p0 = p3;
  }
  if (sub.closed && pts.length > 1 && (pts.last - pts.first).length <= eps) {
    pts.removeLast();
  }
  return pts;
}

/// Points on an arc around [c] from [from], turning by [sweep] radians,
/// both ends excluded.
Iterable<_Pt> _arc(_Pt c, _Pt from, double sweep, double tol) sync* {
  final r = (from - c).length;
  final step = tol >= r ? pi / 2 : 2 * acos(1 - tol / r);
  final n = (sweep.abs() / step).ceil();
  final a0 = atan2(from.y - c.y, from.x - c.x);
  for (var k = 1; k < n; k++) {
    final a = a0 + sweep * k / n;
    yield _Pt(c.x + r * cos(a), c.y + r * sin(a));
  }
}

/// Outline of a stroked polyline: one contour if open, two if closed.
/// Overlaps are left in place: the non-zero rule fills them.
List<List<_Pt>> _strokeOutline(List<_Pt> v, bool closed, _Style s, double tol) {
  final r = s.width / 2;
  if (v.length == 1) {
    // A zero-length subpath shows its caps only.
    final p = v.single, e = _Pt(r, 0);
    return switch (s.cap) {
      'round' => [
        [p + e, ..._arc(p, p + e, 2 * pi, tol)],
      ],
      'square' => [
        [p + _Pt(r, r), p + _Pt(-r, r), p + _Pt(-r, -r), p + _Pt(r, -r)],
      ],
      _ => [],
    };
  }
  final n = v.length, segs = closed ? n : n - 1;
  final dirs = [for (var i = 0; i < segs; i++) (v[(i + 1) % n] - v[i]).unit];
  final lens = [for (var i = 0; i < segs; i++) (v[(i + 1) % n] - v[i]).length];

  // The offset line on one side, with joins at each corner.
  List<_Pt> side(double sign) {
    final out = <_Pt>[];
    if (!closed) out.add(v[0] + dirs[0].normal * (sign * r));
    for (var k = closed ? 0 : 1; k < (closed ? n : n - 1); k++) {
      final i0 = (k - 1 + segs) % segs, i1 = k % segs;
      final d0 = dirs[i0], d1 = dirs[i1], p = v[k];
      final a = p + d0.normal * (sign * r), b = p + d1.normal * (sign * r);
      final turn = atan2(d0.cross(d1), d0.dot(d1));
      if (turn.abs() < 1e-3) {
        out.add(a);
        continue;
      }
      final t = r * tan(turn.abs() / 2);
      if (sign * turn > 0) {
        // Inner side: where the offsets cross, else through the centre line.
        if (turn.abs() < pi * 0.99 && t <= lens[i0] && t <= lens[i1]) {
          out.add(a - d0 * t);
        } else {
          out.addAll([a, p, b]);
        }
      } else if (s.join == 'round') {
        out.addAll([a, ..._arc(p, a, turn, tol), b]);
      } else if (s.join != 'bevel' && 1 / cos(turn.abs() / 2) <= s.miter) {
        out.add(a + d0 * t);
      } else {
        out.addAll([a, b]);
      }
    }
    if (!closed) out.add(v[n - 1] + dirs[segs - 1].normal * (sign * r));
    return out;
  }

  final left = side(1), right = side(-1).reversed.toList();
  if (closed) return [left, right];
  // From the left offset at p round to the right, ahead of direction d.
  List<_Pt> cap(_Pt p, _Pt d) {
    final o = d.normal * r;
    return switch (s.cap) {
      'round' => _arc(p, p + o, -pi, tol).toList(),
      'square' => [p + o + d * r, p - o + d * r],
      _ => [],
    };
  }

  return [
    [
      ...left,
      ...cap(v[n - 1], dirs[segs - 1]),
      ...right,
      ...cap(v[0], dirs[0] * -1),
    ],
  ];
}

Map<String, String> _attrs(String s) {
  final m = {
    for (final a in RegExp(
      r'''([\w:.-]+)\s*=\s*(?:"([^"]*)"|'([^']*)')''',
    ).allMatches(s))
      a[1]!: (a[2] ?? a[3]!).trim(),
  };
  for (final decl in (m.remove('style') ?? '').split(';')) {
    final i = decl.indexOf(':');
    if (i > 0) m[decl.substring(0, i).trim()] = decl.substring(i + 1).trim();
  }
  return m;
}

List<double> _numbers(String s) => RegExp(
  r'[-+]?(?:\d+\.?\d*|\.\d+)(?:[eE][-+]?\d+)?',
).allMatches(s).map((m) => double.parse(m[0]!)).toList();

double _len(String s) => double.parse(s.replaceAll('px', ''));

String _colour(String v) {
  v = v.toLowerCase();
  if (v.startsWith('url(')) throw FormatException('Unsupported paint $v');
  if (RegExp(r'^#[0-9a-f]{3}$').hasMatch(v)) {
    v = '#${v.substring(1).split('').map((c) => '$c$c').join()}';
  }
  return switch (v) {
    'white' => _white,
    'black' => '#000000',
    'transparent' => 'none',
    _ => v,
  };
}

_Affine _transform(String s) {
  var m = _Affine.identity;
  for (final t in RegExp(r'(\w+)\s*\(([^)]*)\)').allMatches(s)) {
    final v = _numbers(t[2]!);
    double at(int i, double or) => i < v.length ? v[i] : or;
    final rad = v[0] * pi / 180;
    m =
        m *
        switch (t[1]) {
          'matrix' => _Affine(v[0], v[1], v[2], v[3], v[4], v[5]),
          'translate' => _Affine(1, 0, 0, 1, v[0], at(1, 0)),
          'scale' => _Affine(v[0], 0, 0, at(1, v[0]), 0, 0),
          'rotate' =>
            _Affine(1, 0, 0, 1, at(1, 0), at(2, 0)) *
                _Affine(cos(rad), sin(rad), -sin(rad), cos(rad), 0, 0) *
                _Affine(1, 0, 0, 1, -at(1, 0), -at(2, 0)),
          'skewX' => _Affine(1, 0, tan(rad), 1, 0, 0),
          'skewY' => _Affine(1, tan(rad), 0, 1, 0, 0),
          _ => throw FormatException('Unsupported transform ${t[1]}'),
        };
  }
  return m;
}

/// Subpaths of a shape element, in its own user space.
List<_Sub> _subpaths(String name, Map<String, String> a) {
  double n(String k) => a[k] == null ? 0 : _len(a[k]!);
  List<_Sub> ellipse(double cx, double cy, double rx, double ry) =>
      rx <= 0 || ry <= 0
      ? []
      : _parsePath(
          'M${cx + rx} ${cy}A$rx $ry 0 0 1 ${cx - rx} $cy'
          'A$rx $ry 0 0 1 ${cx + rx} ${cy}Z',
        );

  switch (name) {
    case 'path':
      return _parsePath(a['d'] ?? '');
    case 'circle':
      return ellipse(n('cx'), n('cy'), n('r'), n('r'));
    case 'ellipse':
      return ellipse(n('cx'), n('cy'), n('rx'), n('ry'));
    case 'line':
      return _parsePath('M${n('x1')} ${n('y1')}L${n('x2')} ${n('y2')}');
    case 'polyline' || 'polygon':
      final v = _numbers(a['points'] ?? '');
      if (v.length < 4) return [];
      return _parsePath('M${v.join(' ')}${name == 'polygon' ? 'Z' : ''}');
    case 'rect':
      final x = n('x'), y = n('y'), w = n('width'), h = n('height');
      if (w <= 0 || h <= 0) return [];
      final rx = min(a['rx'] == null ? n('ry') : n('rx'), w / 2);
      final ry = min(a['ry'] == null ? n('rx') : n('ry'), h / 2);
      return _parsePath(
        rx <= 0 || ry <= 0
            ? 'M$x ${y}h${w}v${h}h${-w}Z'
            : 'M${x + rx} ${y}h${w - 2 * rx}a$rx $ry 0 0 1 $rx $ry'
                  'v${h - 2 * ry}a$rx $ry 0 0 1 ${-rx} $ry'
                  'h${-(w - 2 * rx)}a$rx $ry 0 0 1 ${-rx} ${-ry}'
                  'v${-(h - 2 * ry)}a$rx $ry 0 0 1 $rx ${-ry}Z',
      );
  }
  return [];
}

/// Parses SVG path data into subpaths.
List<_Sub> _parsePath(String d) {
  final tokens = RegExp(
    r'[A-Za-z]|[-+]?(?:\d+\.?\d*|\.\d+)(?:[eE][-+]?\d+)?',
  ).allMatches(d).map((m) => m.group(0)!).toList();
  final subs = <_Sub>[];
  _Sub? sub;
  var i = 0;
  var cmd = '';
  var x = 0.0, y = 0.0, startX = 0.0, startY = 0.0;
  var ctrlX = 0.0, ctrlY = 0.0; // Reflected control point for S/T.
  var lastCmd = '';

  bool isNum(int j) =>
      j < tokens.length && !RegExp('[A-Za-z]').hasMatch(tokens[j]);
  double n() => double.parse(tokens[i++]);
  // Arc flags may run into the next number: "a1 1 0 01.5 2".
  bool flag() {
    final t = tokens[i];
    if (t.length == 1 || t.startsWith('+') || t.startsWith('-')) {
      i++;
    } else {
      tokens[i] = t.substring(1);
    }
    return t[0] == '1';
  }

  void seg(_Pt end, [_Pt? c1, _Pt? c2]) {
    sub ??= (subs..add(_Sub(_Pt(x, y)))).last;
    sub!.segs.add(_Seg(end, c1, c2));
    x = end.x;
    y = end.y;
  }

  void cubic(double x1, double y1, double x2, double y2, double ex, double ey) {
    seg(_Pt(ex, ey), _Pt(x1, y1), _Pt(x2, y2));
    ctrlX = 2 * ex - x2;
    ctrlY = 2 * ey - y2;
  }

  void quad(double x1, double y1, double ex, double ey) {
    seg(_Pt(ex, ey), _Pt(x1, y1));
    ctrlX = 2 * ex - x1;
    ctrlY = 2 * ey - y1;
  }

  // SVG endpoint arc to cubics, per the SVG spec's implementation notes.
  void arc(
    double rx,
    double ry,
    double deg,
    bool large,
    bool sweep,
    double x2,
    double y2,
  ) {
    final x1 = x, y1 = y;
    if (x1 == x2 && y1 == y2) return;
    rx = rx.abs();
    ry = ry.abs();
    if (rx == 0 || ry == 0) return seg(_Pt(x2, y2));
    final phi = deg * pi / 180, cp = cos(phi), sp = sin(phi);
    final dx = (x1 - x2) / 2, dy = (y1 - y2) / 2;
    final xp = cp * dx + sp * dy, yp = -sp * dx + cp * dy;
    final lambda = xp * xp / (rx * rx) + yp * yp / (ry * ry);
    if (lambda > 1) {
      rx *= sqrt(lambda);
      ry *= sqrt(lambda);
    }
    final num = rx * rx * ry * ry - rx * rx * yp * yp - ry * ry * xp * xp;
    final den = rx * rx * yp * yp + ry * ry * xp * xp;
    final coef = sqrt(max(0, num / den)) * (large == sweep ? -1 : 1);
    final cxp = coef * rx * yp / ry, cyp = -coef * ry * xp / rx;
    final cx = cp * cxp - sp * cyp + (x1 + x2) / 2;
    final cy = sp * cxp + cp * cyp + (y1 + y2) / 2;
    double angle(double ux, double uy, double vx, double vy) =>
        atan2(ux * vy - uy * vx, ux * vx + uy * vy);
    final ux = (xp - cxp) / rx, uy = (yp - cyp) / ry;
    final t1 = angle(1, 0, ux, uy);
    var dt = angle(ux, uy, (-xp - cxp) / rx, (-yp - cyp) / ry);
    if (!sweep && dt > 0) dt -= 2 * pi;
    if (sweep && dt < 0) dt += 2 * pi;
    final count = max(1, (dt.abs() / (pi / 2) - 1e-9).ceil());
    final delta = dt / count, k = 4 / 3 * tan(delta / 4);
    _Pt at(double t) => _Pt(
      cx + rx * cos(t) * cp - ry * sin(t) * sp,
      cy + rx * cos(t) * sp + ry * sin(t) * cp,
    );
    _Pt slope(double t) => _Pt(
      -rx * sin(t) * cp - ry * cos(t) * sp,
      -rx * sin(t) * sp + ry * cos(t) * cp,
    );
    for (var j = 0; j < count; j++) {
      final a = t1 + j * delta, b = a + delta;
      final end = j == count - 1 ? _Pt(x2, y2) : at(b);
      final c1 = at(a) + slope(a) * k, c2 = at(b) - slope(b) * k;
      cubic(c1.x, c1.y, c2.x, c2.y, end.x, end.y);
    }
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
    switch (upper) {
      case 'M':
        x = startX = ox + n();
        y = startY = oy + n();
        subs.add(sub = _Sub(_Pt(x, y)));
      case 'L':
        seg(_Pt(ox + n(), oy + n()));
      case 'H':
        seg(_Pt(ox + n(), y));
      case 'V':
        seg(_Pt(x, oy + n()));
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
      case 'A':
        final rx = n(), ry = n(), deg = n();
        final large = flag(), sweep = flag();
        arc(rx, ry, deg, large, sweep, ox + n(), oy + n());
      case 'Z':
        sub?.closed = true;
        sub = null; // A segment after Z with no M starts at the old start.
        x = startX;
        y = startY;
      default:
        throw FormatException('Unsupported path command "$cmd"');
    }
    lastCmd = upper;
  }
  return subs;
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
