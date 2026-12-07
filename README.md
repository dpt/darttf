# darttf

Builds an icon font (TTF) and a Flutter `IconData` class from SVGs. Pure Dart, no dependencies.

## Use

Add as a dev dependency, then:

```sh
dart run darttf icons/icons.json              # rebuild font + class
dart run darttf icons/icons.json new.svg ...  # import SVGs, then rebuild
```

The manifest names the outputs and keeps each icon's codepoint stable. Paths are relative to the manifest's directory, and the SVGs live beside it:

```json
{
  "family": "MyIcons",
  "font": "../assets/fonts/MyIcons.ttf",
  "dart": "../lib/resources/my_icons.dart",
  "icons": {
    "bell": { "file": "bell.svg", "code": "0xe800" }
  }
}
```

Importing copies each SVG next to the manifest, names it in lowerCamelCase from the file name (`arrow-up_02.svg` becomes `arrowUp02`) and gives it the next free codepoint. Re-importing a file replaces its outline and keeps its codepoint.

## Library

Two libraries, usable without the command-line front end:

- `package:darttf/ttf.dart`: TrueType writer. `buildTtf(family, {codepoint: Glyph})` returns the font bytes. A `Glyph` is an advance width plus quadratic contours of `GlyphPoint`s, in font units (1000 per em, 850 ascent, 150 descent). No `dart:io`, so it also runs on the web.
- `package:darttf/svg.dart`: `glyphFromSvg(svg)` converts an SVG document to a `Glyph`.

```dart
final ttf = buildTtf('MyIcons', {0xe800: glyphFromSvg(svgSource)});
```

## Check

```sh
dart run test/check.dart
```

## SVG requirements

- Filled `<path>` elements only. Outline strokes and flatten shapes in the design tool first.
- No `transform` attributes.
- No arc (`A`) commands in paths. Other path commands are supported.

The viewBox height is scaled to 1000 font units (850 ascent, 150 descent), as Fontello does, so icons from a Fontello font convert without visible change.
