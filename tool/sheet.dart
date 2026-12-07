// Draws each SVG beside its glyph, as one SVG sheet, for checking by eye:
//   dart run tool/sheet.dart out.svg a.svg b.svg ...
import 'dart:io';
import 'package:darttf/svg.dart';
import 'package:darttf/ttf.dart';

String glyphPath(Glyph g) {
  final b = StringBuffer();
  for (final c in g.contours) {
    final start = c.indexWhere((p) => p.onCurve);
    final pts = [...c.sublist(start), ...c.sublist(0, start), c[start]];
    String xy(num x, num y) => '$x ${ascent - y} ';
    b.write('M${xy(pts[0].x, pts[0].y)}');
    for (var i = 1; i < pts.length; i++) {
      final p = pts[i];
      if (p.onCurve) {
        b.write('L${xy(p.x, p.y)}');
        continue;
      }
      final n = pts[i + 1];
      final ex = n.onCurve ? n.x : (p.x + n.x) / 2,
          ey = n.onCurve ? n.y : (p.y + n.y) / 2;
      b.write('Q${xy(p.x, p.y)}${xy(ex, ey)}');
      if (n.onCurve) i++;
    }
    b.write('Z');
  }
  return b.toString();
}

void main(List<String> args) {
  const cell = 96, cols = 6;
  final out = StringBuffer();
  var k = 0;
  for (final f in args.skip(1)) {
    final src = File(f).readAsStringSync();
    Glyph g;
    try {
      g = glyphFromSvg(src);
    } catch (_) {
      continue;
    }
    final x = (k % cols) * cell * 2.2, y = (k ~/ cols) * (cell + 16);
    final src2 = src.replaceAll(RegExp(r'<\?xml.*?\?>', dotAll: true), '');
    final open = RegExp(r'<svg\b[^>]*>').firstMatch(src2)!;
    final tag = open[0]!
        .replaceAll(
          RegExp(r'\s(width|height|x|y|preserveAspectRatio)="[^"]*"'),
          '',
        )
        .replaceFirst(
          '<svg',
          '<svg x="$x" y="$y" width="$cell" height="$cell" preserveAspectRatio="xMinYMin meet"',
        );
    out.write(src2.replaceRange(open.start, open.end, tag));
    out.write(
      '<svg x="${x + cell * 1.05}" y="$y" width="$cell" height="$cell" viewBox="0 0 ${g.advance} 1000" preserveAspectRatio="xMinYMin meet">'
      '<rect width="${g.advance}" height="1000" fill="#eef"/><path d="${glyphPath(g)}" fill="#000"/></svg>',
    );
    out.write(
      '<text x="$x" y="${y + cell + 12}" font-size="10">${f.split('/').last}</text>',
    );
    k++;
  }
  final rows = (k + cols - 1) ~/ cols;
  File(args.first).writeAsStringSync(
    '<svg xmlns="http://www.w3.org/2000/svg" width="${cols * cell * 2.2}" height="${rows * (cell + 16)}">'
    '<rect width="100%" height="100%" fill="#ccc"/>$out</svg>',
  );
}
