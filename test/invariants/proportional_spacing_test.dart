// test/invariants/proportional_spacing_test.dart
//
// `GrandStaffPainter.proportionalSpacing` spaces each system's notes in
// proportion to musical time, so that a playhead moving at one constant speed
// arrives at every note as it starts to sound. Engraved spacing grows
// sub-linearly with duration (a half gets far less than twice a quarter's
// room), so a playhead that follows engraved notes changes speed at every
// note of a different length.

import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_notemus/flutter_notemus.dart';

import '../support/ink_probe.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late SmuflMetadata metadata;
  setUpAll(() async {
    metadata = SmuflMetadata();
    await metadata.load();
    // The pixel-measuring test needs the real glyphs, not Ahem.
    final bytes = await File('assets/smufl/Bravura.otf').readAsBytes();
    await (FontLoader('packages/flutter_notemus/Bravura')
          ..addFont(Future.value(ByteData.view(bytes.buffer))))
        .load();
  });

  const ss = 12.0;

  Note n(String s, int o, DurationType d) =>
      Note(pitch: Pitch(step: s, octave: o), duration: MusicDuration(d));

  Measure bar(List<MusicalElement> body, {bool first = false, ClefType clef = ClefType.treble}) => Measure()
    ..elements.addAll([
      if (first) Clef(clefType: clef),
      if (first) TimeSignature(numerator: 4, denominator: 4),
      ...body,
    ]);

  GrandStaffPainter paint(List<Measure> treble, List<Measure> bass,
          {required bool proportional, double width = 1100}) =>
      GrandStaffPainter(
        staffGroup: StaffGroup(bracket: BracketType.brace, staves: [
          Staff(measures: treble),
          Staff(measures: bass),
        ]),
        staffSpace: ss,
        metadata: metadata,
        availableWidth: width,
        theme: const MusicScoreTheme(),
        proportionalSpacing: proportional,
      );

  List<double> noteXs(GrandStaffPainter p, int staff, {int system = 0}) => [
        for (final e in p.alignedSystem(system)[staff])
          if (e.element is Note) e.position.dx,
      ];

  List<double> barlineXs(GrandStaffPainter p, int staff) => [
        for (final e in p.alignedSystem(0)[staff])
          if (e.element is Barline) e.position.dx,
      ];

  // Treble: half, eighth, eighth, quarter | four quarters.
  // Bass: a whole | a half and two quarters.
  List<Measure> treble() => [
        bar(first: true, [
          n('C', 5, DurationType.half),
          n('D', 5, DurationType.eighth),
          n('E', 5, DurationType.eighth),
          n('F', 5, DurationType.quarter),
        ]),
        bar([
          n('G', 5, DurationType.quarter),
          n('A', 5, DurationType.quarter),
          n('B', 5, DurationType.quarter),
          n('C', 6, DurationType.quarter),
        ]),
      ];
  List<Measure> bass() => [
        bar(first: true, clef: ClefType.bass, [n('C', 3, DurationType.whole)]),
        bar([
          n('G', 2, DurationType.half),
          n('A', 2, DurationType.quarter),
          n('B', 2, DurationType.quarter),
        ]),
      ];

  test('notes sit at x proportional to onset, across the barline too', () {
    final p = paint(treble(), bass(), proportional: true);
    final xs = noteXs(p, 0);
    // Onsets in whole notes: 0, 1/2, 5/8, 3/4 | 1, 5/4, 3/2, 7/4.
    const onsets = [0.0, 0.5, 0.625, 0.75, 1.0, 1.25, 1.5, 1.75];
    expect(xs.length, onsets.length);
    final rate = (xs.last - xs.first) / (onsets.last - onsets.first);
    for (var i = 0; i < xs.length; i++) {
      expect(xs[i], closeTo(xs.first + onsets[i] * rate, 0.01), reason: 'note $i');
    }
  });

  test('the barline sits between the last note of its bar and the next note', () {
    final p = paint(treble(), bass(), proportional: true);
    final xs = noteXs(p, 0);
    final barline = barlineXs(p, 0).first;
    expect(barline, greaterThan(xs[3]));
    expect(barline, lessThan(xs[4]));
  });

  test('staves still share an x at every common onset', () {
    final p = paint(treble(), bass(), proportional: true);
    final top = noteXs(p, 0);
    final bottom = noteXs(p, 1);
    // Bass onsets 0 | 1, 3/2, 7/4 meet treble notes 0, 4, 6, 7. (Engraved
    // alignment anchors the barline here instead, which leaves the two
    // downbeats apart.)
    expect(bottom[0], closeTo(top[0], 0.01));
    expect(bottom[1], closeTo(top[4], 0.01));
    expect(bottom[2], closeTo(top[6], 0.01));
    expect(bottom[3], closeTo(top[7], 0.01));
  });

  test('the system keeps its engraved width', () {
    final on = paint(treble(), bass(), proportional: true);
    final off = paint(treble(), bass(), proportional: false);
    expect(noteXs(on, 0).first, closeTo(noteXs(off, 0).first, 0.01));
    expect(barlineXs(on, 0).last, closeTo(barlineXs(off, 0).last, 0.01));
    expect(on.systemCount, off.systemCount);
  });

  test('off by default: engraved spacing is unchanged and sub-linear', () {
    final byDefault = GrandStaffPainter(
      staffGroup: StaffGroup(bracket: BracketType.brace, staves: [
        Staff(measures: treble()),
        Staff(measures: bass()),
      ]),
      staffSpace: ss,
      metadata: metadata,
      availableWidth: 1100,
      theme: const MusicScoreTheme(),
    );
    final off = paint(treble(), bass(), proportional: false);
    expect(noteXs(byDefault, 0), noteXs(off, 0));
    final xs = noteXs(off, 0);
    // The half note's gap is less than twice a quarter's in engraving.
    expect(xs[1] - xs[0], lessThan(2 * (xs[5] - xs[4]) - 1));
  });

  test('a system too dense for one rate keeps engraved spacing', () {
    // A half note then sixteen 32nds, narrow: one rate would give each 32nd a
    // sliver of the half note's room, below the 1.4 staff space note gap.
    List<Measure> dense() => [
          bar(first: true, [
            n('C', 5, DurationType.half),
            for (var i = 0; i < 16; i++) n('D', 5, DurationType.thirtySecond),
          ]),
        ];
    List<Measure> rest() => [bar(first: true, clef: ClefType.bass, [n('C', 3, DurationType.whole)])];
    final on = paint(dense(), rest(), proportional: true, width: 420);
    final off = paint(dense(), rest(), proportional: false, width: 420);
    expect(noteXs(on, 0), noteXs(off, 0));
    expect(barlineXs(on, 0), barlineXs(off, 0));
  });

  // The painted barlines are the first staff's, drawn down the whole system, so
  // barline clearance is theirs against every staff's ink.

  Rest rest(DurationType d) => Rest(duration: MusicDuration(d));
  List<Note> quarters(String step, int octave) =>
      [for (var i = 0; i < 4; i++) n(step, octave, DurationType.quarter)];

  /// The x of every element on every staff.
  List<List<double>> allXs(GrandStaffPainter p) => [
        for (final staff in p.alignedSystem(0))
          [for (final e in staff) e.position.dx],
      ];

  /// The drawn barline closing bar [barIndex] keeps its margins on every staff.
  void expectDrawnBarlineClears(GrandStaffPainter p, int barIndex) {
    final bar = p
        .alignedSystem(0)
        .first
        .where((e) => e.element is Barline)
        .elementAt(barIndex);
    for (final staff in p.alignedSystem(0)) {
      final events = [
        for (final e in staff)
          if (e.element is Note || e.element is Rest) e,
      ];
      final before = events.lastWhere((e) => e.onset < bar.onset - 1e-9);
      final after = events.firstWhere((e) => e.onset >= bar.onset - 1e-9);
      expect(bar.position.dx - before.position.dx,
          greaterThanOrEqualTo(2.0 * ss - 1e-6));
      expect(after.position.dx - bar.position.dx,
          greaterThanOrEqualTo(0.6 * ss - 1e-6));
    }
  }

  test(
      'the drawn barline is measured against every staff, not each staff '
      'against its own', () {
    // The bass's own barline sits far left of its bar-2 whole rest, so after
    // the remap it crowds the last quarter. That barline is never painted.
    GrandStaffPainter build(bool proportional) => paint(
          [
            bar(first: true, quarters('C', 5)),
            bar([n('C', 5, DurationType.whole)]),
          ],
          [
            bar(first: true, clef: ClefType.bass, quarters('C', 3)),
            bar([rest(DurationType.whole)]),
          ],
          proportional: proportional,
          width: 4000,
        );
    final on = build(true);
    expect(allXs(on), isNot(allXs(build(false))));
    expectDrawnBarlineClears(on, 0);
  });

  test('a note-crowded barline on a correct grid still rejects', () {
    // The bass's last note of bar 1 is an eighth. Its proportional room, less
    // the 0.6 staff spaces before the downbeat, is under the 2.0 the drawn
    // barline needs after a note (the notes themselves are far enough apart).
    // The same bar ending in a quarter has room.
    GrandStaffPainter build(List<Note> ending, {required bool proportional}) =>
        paint(
          [
            bar(first: true, [n('C', 5, DurationType.whole)]),
            bar([n('C', 5, DurationType.whole)]),
          ],
          [
            bar(first: true, clef: ClefType.bass, [
              n('C', 3, DurationType.half),
              n('C', 3, DurationType.quarter),
              ...ending,
            ]),
            bar([n('C', 3, DurationType.whole)]),
          ],
          proportional: proportional,
          width: 4000,
        );
    final roomy = [n('C', 3, DurationType.quarter)];
    expect(allXs(build(roomy, proportional: true)),
        isNot(allXs(build(roomy, proportional: false))));
    expectDrawnBarlineClears(build(roomy, proportional: true), 0);

    final crowded = [
      n('C', 3, DurationType.eighth),
      n('C', 3, DurationType.eighth),
    ];
    expect(allXs(build(crowded, proportional: true)),
        allXs(build(crowded, proportional: false)));
  });

  test('note-to-note clearance is still measured per staff', () {
    // Only the bass is too dense (sixteen 32nds under a whole note), and it is
    // dense at the start, so both barline margins hold.
    GrandStaffPainter build(bool proportional) => paint(
          [bar(first: true, [n('C', 5, DurationType.whole)])],
          [
            bar(first: true, clef: ClefType.bass, [
              for (var i = 0; i < 16; i++)
                n('D', 3, DurationType.thirtySecond),
              n('C', 3, DurationType.half),
            ]),
          ],
          proportional: proportional,
          width: 420,
        );
    expect(allXs(build(true)), allXs(build(false)));
  });

  // AB#7110: a barline that shares its onset with a note is not an anchor, so
  // its x comes from musical time, not from its neighbours' engraved x.

  // Ode to Joy (beta pack, level 1): the right hand plays bars 1-8 over whole
  // bar rests, then the left hand plays bars 9-16 under them.
  List<MusicalElement> odeBar(String notes, int octave) => [
        for (final spec in notes.split(' '))
          n(
            spec[0],
            octave,
            spec.length > 1 ? DurationType.half : DurationType.quarter,
          ),
      ];
  const odeRight = [
    'E E F G', 'G F E D', 'C C D E', 'E D D2', //
    'E E F G', 'G F E D', 'C C D E', 'D C C2',
  ];
  const odeLeft = [
    'D D E C', 'D E E C', 'D E E D', 'C D G2', //
    'E E F G', 'G F E D', 'C C D E', 'D C C2',
  ];
  List<Measure> odeTreble() => [
        for (var i = 0; i < 16; i++)
          bar(
            first: i == 0,
            i < 8 ? odeBar(odeRight[i], 4) : [rest(DurationType.whole)],
          ),
      ];
  List<Measure> odeBass() => [
        for (var i = 0; i < 16; i++)
          bar(
            first: i == 0,
            clef: ClefType.bass,
            i < 8 ? [rest(DurationType.whole)] : odeBar(odeLeft[i - 8], 3),
          ),
      ];
  GrandStaffPainter ode({bool proportional = true}) => GrandStaffPainter(
        staffGroup: StaffGroup(bracket: BracketType.brace, staves: [
          Staff(measures: odeTreble()),
          Staff(measures: odeBass()),
        ]),
        staffSpace: ss,
        metadata: metadata,
        availableWidth: 100000,
        theme: const MusicScoreTheme(),
        proportionalSpacing: proportional,
        measuresPerSystem: 16,
      );

  test(
      'a dropped barline is placed by musical time, not interpolated between '
      'notes', () {
    final p = ode();
    final bass = [
      for (final e in p.alignedSystem(0)[1])
        if (e.element is Note) e,
    ];
    // The other staff's whole rest, centred on the downbeat, reaches past the
    // 0.6 staff space margin less the clearance, so the line stops one thin
    // barline's width short of it.
    final thin =
        metadata.getEngravingDefault('thinBarlineThickness', 0.16) * ss;
    final restHalf =
        metadata.getGlyphAdvanceWidth('restWhole')! / 2 * ss;
    // Bar 9 spans onsets 8 to 9.
    for (var onset = 9.0; onset < 15.5; onset += 1) {
      final last = bass.lastWhere((e) => e.onset < onset - 1e-9);
      final next = bass.firstWhere((e) => e.onset >= onset - 1e-9);
      for (var staff = 0; staff < 2; staff++) {
        final barline = p.alignedSystem(0)[staff].singleWhere(
            (e) => e.element is Barline && (e.onset - onset).abs() < 1e-9);
        final reason = 'barline at onset $onset, staff $staff';
        expect(barline.position.dx, greaterThan(last.position.dx),
            reason: reason);
        expect(barline.position.dx, lessThan(next.position.dx), reason: reason);
        expect(barline.position.dx + thin / 2,
            closeTo(next.position.dx - math.max(0.6 * ss, restHalf + thin),
                0.01),
            reason: reason);
      }
    }
    // And the system is on the time grid at all: one rate for every note.
    final rate = (bass.last.position.dx - bass.first.position.dx) /
        (bass.last.onset - bass.first.onset);
    for (final note in bass) {
      expect(
          note.position.dx,
          closeTo(
              bass.first.position.dx +
                  (note.onset - bass.first.onset) * rate,
              0.01),
          reason: 'note at onset ${note.onset}');
    }
  });

  GrandStaffPainter single(List<MusicalElement> secondBar,
          {List<MusicalElement>? firstBar}) =>
      GrandStaffPainter(
        staffGroup: StaffGroup(bracket: BracketType.brace, staves: [
          Staff(measures: [
            bar(
              first: true,
              firstBar ??
                  [
                    n('C', 5, DurationType.half),
                    n('D', 5, DurationType.quarter),
                    n('F', 5, DurationType.quarter),
                  ],
            ),
            bar(secondBar),
          ]),
        ]),
        staffSpace: ss,
        metadata: metadata,
        availableWidth: 4000,
        theme: const MusicScoreTheme(),
        proportionalSpacing: true,
        measuresPerSystem: 2,
      );

  // The x of the closing barline and the content width, recorded from c8a48fc.
  Map<String, ({GrandStaffPainter painter, double closing, double width})>
      recorded() => {
            'two staves': (
              painter: paint(treble(), bass(), proportional: true),
              closing: 575.946,
              width: 620.346,
            ),
            'ode to joy': (
              painter: ode(),
              closing: 3883.224,
              width: 3927.624,
            ),
            'one staff, quarters': (
              painter: single(quarters('G', 5)),
              closing: 544.125,
              width: 588.525,
            ),
            'one staff, whole': (
              painter: single([n('G', 5, DurationType.whole)]),
              closing: 381.741,
              width: 426.141,
            ),
          };

  test('an anchored barline keeps the x it has at c8a48fc', () {
    for (final MapEntry(key: name, value: f) in recorded().entries) {
      for (final staff in f.painter.alignedSystem(0)) {
        expect(staff.lastWhere((e) => e.element is Barline).position.dx,
            closeTo(f.closing, 0.001),
            reason: name);
      }
    }
  });

  test('contentWidth is what it was at c8a48fc', () {
    for (final MapEntry(key: name, value: f) in recorded().entries) {
      expect(f.painter.contentWidth, closeTo(f.width, 0.001), reason: name);
    }
  });

  test('the second line of a double barline keeps the after-barline margin', () {
    final p = paint(
      [
        bar(first: true, [
          ...quarters('C', 5),
          Barline(type: BarlineType.double),
        ]),
        bar(quarters('D', 5)),
      ],
      [
        bar(first: true, clef: ClefType.bass, quarters('C', 3)),
        bar(quarters('D', 3)),
      ],
      proportional: true,
      width: 4000,
    );
    final barline = p
        .alignedSystem(0)
        .first
        .firstWhere((e) => e.element is Barline);
    final downbeat = noteXs(p, 0)[4];
    // The second line is drawn 0.45 staff spaces right of the first.
    final thin =
        metadata.getEngravingDefault('thinBarlineThickness', 0.16) * ss;
    expect(downbeat - (barline.position.dx + 0.45 * ss + thin / 2),
        closeTo(0.6 * ss, 0.01));
  });

  test('a single-staff layout keeps its notes; only the dropped barline moves',
      () {
    // Positions recorded from c8a48fc: one system that adopts the proportional
    // grid, and one that declines it. Index 3 of the first is the barline
    // between the bars, which shares its onset with the next note.
    List<double> xs(GrandStaffPainter p) => [
          for (final e in p.alignedSystem(0).first)
            if (e.element is Note || e.element is Barline) e.position.dx,
        ];

    void expectXs(List<double> actual, List<double> recorded) {
      expect(actual.length, recorded.length);
      for (var i = 0; i < actual.length; i++) {
        expect(actual[i], closeTo(recorded[i], 0.001), reason: 'element $i');
      }
    }

    expectXs(xs(single(quarters('G', 5))), const [
      116.208, 223.187, 276.677, 330.166 - (0.6 + 0.08) * ss, //
      330.166, 383.656, 437.146, 490.635, 544.125,
    ]);
    expectXs(
      xs(single(
        [n('G', 5, DurationType.whole)],
        firstBar: [
          n('C', 5, DurationType.half),
          n('D', 5, DurationType.quarter),
          n('E', 5, DurationType.eighth),
          n('F', 5, DurationType.eighth),
        ],
      )),
      const [116.208, 189.165, 244.725, 288.223, 338.383, 368.383, 424.639],
    );
  });

  // The two tests below share no input with the placement: they rebuild what
  // is painted from the glyphs' SMuFL bounding boxes and the renderers'
  // offsets, not from `elementLeftExtent` or the painter's spacing margins.

  /// The horizontal band of each line painted for the barline at [x].
  List<(double, double)> barlineBands(BarlineType type, double x) {
    final thin =
        metadata.getEngravingDefault('thinBarlineThickness', 0.16) * ss;
    final thick =
        metadata.getEngravingDefault('thickBarlineThickness', 0.5) * ss;
    (double, double) band(double centre, double width) =>
        (centre - width / 2, centre + width / 2);
    return switch (type) {
      BarlineType.final_ || BarlineType.lightHeavy => [
          band(x, thin),
          band(x + thin * 0.5 + ss * 0.45 + thick * 0.5, thick),
        ],
      BarlineType.double => [band(x, thin), band(x + ss * 0.45, thin)],
      _ => [band(x, thin)],
    };
  }

  /// Leftmost and middle notehead offsets of a chord, in px: a stem-down
  /// second puts the lower note 1.04 noteheads left of the others. The chords
  /// here hold at most one second, all above the middle line when they do.
  ({double min, double mid}) cluster(Chord chord) {
    final steps = [
      for (final note in chord.notes)
        note.pitch.octave * 7 + 'CDEFGAB'.indexOf(note.pitch.step),
    ]..sort();
    final second = [
      for (var i = 1; i < steps.length; i++) steps[i] - steps[i - 1],
    ].contains(1);
    final head = metadata
        .getGlyphInfo(chord.duration.type.glyphName)!
        .boundingBox!;
    final min = second ? -1.04 * head.width * ss : 0.0;
    return (min: min, mid: min / 2);
  }

  /// The bands of the fermata, mordent, grace note and arpeggio of a note or chord at
  /// [x], from the renderer's offsets.
  List<(double, double)> ornamentBands(MusicalElement element, double x) {
    final note = element is Note ? element : null;
    final chord = element is Chord ? element : null;
    final ornaments = note?.ornaments ?? chord!.ornaments;
    final type = note?.duration.type ?? chord!.duration.type;
    final head = metadata.getGlyphInfo(type.glyphName)!.boundingBox!;
    final offsets = chord == null ? (min: 0.0, mid: 0.0) : cluster(chord);
    final centre =
        x + (head.bBoxSwX + head.bBoxNeX) / 2 * ss + offsets.mid;
    final bands = <(double, double)>[];
    for (final ornament in ornaments) {
      if (ornament.type == OrnamentType.fermata ||
          ornament.type == OrnamentType.mordent) {
        // Drawn with its bbox centre on the notehead centre, offset in full
        // staff spaces while the glyph itself is scaled.
        final box = metadata
            .getGlyphInfo(ornament.type == OrnamentType.fermata
                ? 'fermataAbove'
                : 'ornamentMordent')!
            .boundingBox!;
        final origin = centre - box.centerX * ss;
        final size = chord == null ? 0.85 : 0.9;
        bands.add((
          origin + box.bBoxSwX * size * ss,
          origin + box.bBoxNeX * size * ss,
        ));
      } else if (ornament.type == OrnamentType.acciaccatura) {
        // The same quirk: centred in full staff spaces, painted at 0.6.
        final box = metadata
            .getGlyphInfo('graceNoteAcciaccaturaStemUp')!
            .boundingBox!;
        final accidental = note != null
            ? note.pitch.accidentalType != null
            : chord!.notes.any((n) => n.pitch.accidentalType != null);
        final origin =
            centre - (accidental ? 2.8 : 1.5) * ss - box.centerX * ss;
        bands.add((
          origin + box.bBoxSwX * 0.6 * ss,
          origin + box.bBoxNeX * 0.6 * ss,
        ));
      } else if (ornament.type == OrnamentType.arpeggio) {
        // Rotated, so the box height is the horizontal extent, and the ink is
        // centred 0.4 staff spaces left of the anchor.
        final box =
            metadata.getGlyphInfo('wiggleArpeggiatoUp')!.boundingBox!;
        final anchor = chord == null ? centre : x + offsets.min;
        bands.add((
          anchor - (0.4 + box.height / 2) * ss,
          anchor - (0.4 - box.height / 2) * ss,
        ));
      }
    }
    return bands;
  }

  /// The horizontal bands of ink painted for [e]: noteheads and accidentals
  /// are drawn from their origin, rests and dynamics are centred on it, and
  /// ornaments are placed as in [ornamentBands].
  ///
  /// Text (expression, tempo, lyrics) is not listed: tests render it in the
  /// Ahem font, so its geometry here is not what a reader sees. Text geometry
  /// is therefore NOT validated against barlines.
  List<(double, double)> inkBands(PositionedElement e) {
    final x = e.position.dx;
    final element = e.element;
    if (element is Note) {
      final head = metadata
          .getGlyphInfo(element.duration.type.glyphName)!
          .boundingBox!;
      final bands = [(x + head.bBoxSwX * ss, x + head.bBoxNeX * ss)];
      final name = element.pitch.accidentalGlyph;
      if (name != null) {
        final box = metadata.getGlyphInfo(name)!.boundingBox!;
        final cutOut = metadata
                .getGlyphAnchor(element.duration.type.glyphName, 'cutOutNW')
                ?.dx ??
            0;
        final origin = x + (-(box.width + 0.25) + (cutOut > 0 ? cutOut : 0)) * ss;
        bands.add((origin + box.bBoxSwX * ss, origin + box.bBoxNeX * ss));
      }
      return bands..addAll(ornamentBands(element, x));
    }
    if (element is Chord) {
      final head = metadata
          .getGlyphInfo(element.duration.type.glyphName)!
          .boundingBox!;
      return [
        (x + cluster(element).min + head.bBoxSwX * ss, x + head.bBoxNeX * ss),
        ...ornamentBands(element, x),
      ];
    }
    if (element is Rest) {
      final box = metadata
          .getGlyphInfo(element.duration.type == DurationType.whole
              ? 'restWhole'
              : 'restQuarter')!
          .boundingBox!;
      return [(x - box.width / 2 * ss, x + box.width / 2 * ss)];
    }
    if (element is Dynamic) {
      const glyphs = {DynamicType.p: 'dynamicPiano', DynamicType.f: 'dynamicForte'};
      final name = glyphs[element.type]!;
      final box = metadata.getGlyphInfo(name)!.boundingBox!;
      final origin = x - metadata.getGlyphAdvanceWidth(name)! / 2 * ss;
      return [(origin + box.bBoxSwX * ss, origin + box.bBoxNeX * ss)];
    }
    return const [];
  }

  Note sharp(String s, int o, DurationType d) => Note(
      pitch: Pitch(step: s, octave: o, alter: 1), duration: MusicDuration(d));

  /// Every downbeat that can put ink beside a barline: an accidental, a rest,
  /// a fermata, a dynamic on the top staff, and a double and an interior final
  /// barline.
  GrandStaffPainter crowdedDownbeats() => GrandStaffPainter(
        staffGroup: StaffGroup(bracket: BracketType.brace, staves: [
          Staff(measures: [
            bar(first: true, quarters('C', 5)),
            bar([
              sharp('F', 5, DurationType.quarter),
              n('G', 5, DurationType.quarter),
              n('A', 5, DurationType.half),
              Barline(type: BarlineType.double),
            ]),
            bar([
              Dynamic(type: DynamicType.p),
              ...quarters('D', 5),
              Barline(type: BarlineType.lightHeavy),
            ]),
            bar([Dynamic(type: DynamicType.f), ...quarters('E', 5)]),
          ]),
          Staff(measures: [
            bar(first: true, clef: ClefType.bass, quarters('C', 3)),
            bar([rest(DurationType.quarter), ...quarters('D', 3).take(3)]),
            bar([sharp('F', 3, DurationType.whole)]),
            bar([
              Note(
                pitch: const Pitch(step: 'E', octave: 3),
                duration: const MusicDuration(DurationType.quarter),
                ornaments: [Ornament(type: OrnamentType.fermata)],
              ),
              ...quarters('E', 3).take(3),
            ]),
          ]),
        ]),
        staffSpace: ss,
        metadata: metadata,
        availableWidth: 4000,
        theme: const MusicScoreTheme(),
        proportionalSpacing: true,
        measuresPerSystem: 4,
      );

  /// Asserts no painted barline line crosses or touches any painted ink in
  /// [p]: zero clearance is a failure.
  void expectNoInkCrossed(GrandStaffPainter p) {
    final staves = p.alignedSystem(0);
    final crossed = <String>[];
    for (final bar in staves.first.where((e) => e.element is Barline)) {
      final type = (bar.element as Barline).type;
      for (final (left, right) in barlineBands(type, bar.position.dx)) {
        for (var s = 0; s < staves.length; s++) {
          for (final e in staves[s]) {
            for (final (inkLeft, inkRight) in inkBands(e)) {
              final overlap = (right < inkRight ? right : inkRight) -
                  (left > inkLeft ? left : inkLeft);
              if (overlap > -1e-6) {
                crossed.add('barline ${bar.onset} $type crosses '
                    '${e.element.runtimeType} ${e.onset} staff $s by '
                    '${overlap.toStringAsFixed(2)}');
              }
            }
          }
        }
      }
    }
    expect(crossed, isEmpty);
  }

  test('no painted barline line intersects any painted ink', () {
    final p = crowdedDownbeats();
    // On the time grid: one rate for every bass note.
    final bass = [
      for (final e in p.alignedSystem(0)[1])
        if (e.element is Note) e,
    ];
    final rate = (bass.last.position.dx - bass.first.position.dx) /
        (bass.last.onset - bass.first.onset);
    for (final note in bass) {
      expect(
          note.position.dx,
          closeTo(
              bass.first.position.dx + (note.onset - bass.first.onset) * rate,
              0.01));
    }
    expectNoInkCrossed(p);
  });

  test('a dynamic stays on the side of the barline the engraver put it on', () {
    // Clavara o1: a direction closing a whole-bar rest is engraved ahead of
    // the centred rest, so the time remap carries it into the bar before.
    GrandStaffPainter build(bool proportional) => paint(
          [
            bar(first: true, [rest(DurationType.whole)]),
            bar([rest(DurationType.whole), Dynamic(type: DynamicType.p)]),
            bar(quarters('C', 5)),
          ],
          [
            bar(first: true, clef: ClefType.bass, quarters('C', 3)),
            bar(quarters('D', 3)),
            bar(quarters('E', 3)),
          ],
          proportional: proportional,
          width: 4000,
        );
    for (final proportional in [false, true]) {
      final top = build(proportional).alignedSystem(0).first;
      final barlines = [
        for (final e in top)
          if (e.element is Barline) e.position.dx,
      ];
      final dynamic_ = top.singleWhere((e) => e.element is Dynamic);
      final reason = 'proportional: $proportional';
      expect(dynamic_.position.dx, greaterThan(barlines[0]), reason: reason);
      expect(dynamic_.position.dx, lessThan(barlines[1]), reason: reason);
    }
    // And the system did adopt the time grid.
    expect(allXs(build(true)), isNot(allXs(build(false))));
    expectNoInkCrossed(build(true));
  });

  test('the painted barline clears a downbeat only the bass staff has', () {
    // The treble ends a bar before the bass, so only the bass has an event on
    // the second downbeat, while the line painted there is the treble's. Given
    // no clearance the line lands on the downbeat itself, and the whole system
    // loses the time grid.
    GrandStaffPainter build(bool proportional) => paint(
          [treble().first],
          [
            bar(first: true, clef: ClefType.bass, [
              n('C', 3, DurationType.half),
              n('D', 3, DurationType.eighth),
              n('E', 3, DurationType.eighth),
              n('F', 3, DurationType.quarter),
            ]),
            bar([
              sharp('F', 3, DurationType.quarter),
              ...quarters('D', 3).take(3),
            ]),
          ],
          proportional: proportional,
          width: 4000,
        );
    final p = build(true);
    // And the system did adopt the time grid.
    expect(allXs(p), isNot(allXs(build(false))));
    expectNoInkCrossed(p);
  });

  // When the Saints (beta pack, level 1), bars 1-4: a quarter closes bar 1 and
  // the next downbeat has a whole bar rest in the bass, whose left half reaches
  // back past the downbeat. Keeping the barline the full after-barline margin
  // from that ink as well leaves the quarter 1.99 of its 2.0 staff spaces.
  GrandStaffPainter saints() {
    List<MusicalElement> pickup() => [
          rest(DurationType.quarter),
          n('C', 4, DurationType.quarter),
          n('E', 4, DurationType.quarter),
          n('F', 4, DurationType.quarter),
        ];
    return GrandStaffPainter(
      staffGroup: StaffGroup(bracket: BracketType.brace, staves: [
        Staff(measures: [
          bar(first: true, pickup()),
          bar([n('G', 4, DurationType.whole)]),
          bar(pickup()),
          bar([n('G', 4, DurationType.whole)]),
        ]),
        Staff(measures: [
          for (var i = 0; i < 4; i++)
            bar(first: i == 0, clef: ClefType.bass, [rest(DurationType.whole)]),
        ]),
      ]),
      staffSpace: ss,
      metadata: metadata,
      availableWidth: 100000,
      theme: const MusicScoreTheme(),
      proportionalSpacing: true,
      measuresPerSystem: 4,
    );
  }

  test('a system short of room only for the wider barline margin still adopts',
      () {
    final p = saints();
    final notes = [
      for (final e in p.alignedSystem(0).first)
        if (e.element is Note) e,
    ];
    final rate = (notes.last.position.dx - notes.first.position.dx) /
        (notes.last.onset - notes.first.onset);
    for (final note in notes) {
      expect(
          note.position.dx,
          closeTo(
              notes.first.position.dx +
                  (note.onset - notes.first.onset) * rate,
              0.01),
          reason: 'note at onset ${note.onset}');
    }
    expectDrawnBarlineClears(p, 0);
    expectNoInkCrossed(p);
  });

  List<Ornament> ornament(OrnamentType type) => [Ornament(type: type)];

  Note graced({double alter = 0, AccidentalType? accidentalType}) => Note(
        pitch: Pitch(
            step: 'F',
            octave: 5,
            alter: alter,
            accidentalType: accidentalType),
        duration: const MusicDuration(DurationType.half),
        ornaments: ornament(OrnamentType.acciaccatura),
      );

  Chord chord(List<String> steps, OrnamentType type) => Chord(
        notes: [for (final s in steps) n(s, 5, DurationType.half)],
        duration: const MusicDuration(DurationType.half),
        ornaments: ornament(type),
      );

  /// Downbeats whose grace note, arpeggio or cluster-anchored ornament reaches
  /// left of the element's origin.
  Map<String, MusicalElement Function()> ornamentedDownbeats() => {
        // Crossed nothing before the grace was measured, but only because
        // all of it sat left of the line, in the previous bar.
        'grace, no accidental': () => graced(),
        'grace, altered': () => graced(alter: 1),
        'grace, written accidental': () =>
            graced(alter: 1, accidentalType: AccidentalType.sharp),
        'grace, stem-down cluster': () =>
            chord(['C', 'D', 'G'], OrnamentType.acciaccatura),
        'arpeggio, chord': () =>
            chord(['C', 'E', 'G'], OrnamentType.arpeggio),
        'arpeggio, stem-down cluster': () =>
            chord(['C', 'D', 'G'], OrnamentType.arpeggio),
        // Wide enough to reach past the cluster's own displaced notehead.
        'mordent, stem-down cluster': () =>
            chord(['C', 'D', 'G'], OrnamentType.mordent),
      };

  for (final MapEntry(key: name, value: make)
      in ornamentedDownbeats().entries) {
    test('the painted barline clears the downbeat ink: $name', () {
      final downbeat = make();
      // A whole note first: an ornament this wide leaves no room on the time
      // grid after a quarter.
      final p = single([downbeat, n('G', 5, DurationType.half)],
          firstBar: [n('C', 5, DurationType.whole)]);
      expectNoInkCrossed(p);
      // And the system did adopt the time grid: the whole note gets twice the
      // half note's room, which engraved spacing never gives it.
      final xs = [
        for (final e in p.alignedSystem(0).first)
          if (e.element is Note || e.element is Chord) e.position.dx,
      ];
      expect(xs[1] - xs[0], closeTo(2 * (xs[2] - xs[1]), 0.01));
      // Ink wholly left of the line crosses nothing but is in the wrong bar.
      final top = p.alignedSystem(0).first;
      final bar = top.firstWhere((e) => e.element is Barline);
      final thin =
          metadata.getEngravingDefault('thinBarlineThickness', 0.16) * ss;
      final at = top.firstWhere((e) => e.element == downbeat);
      for (final (left, _) in inkBands(at)) {
        expect(left, greaterThan(bar.position.dx + thin / 2));
      }
    });
  }

  /// What is engraved between a barline and its downbeat and takes no time.
  Map<String, List<MusicalElement> Function()> downbeatSigns() => {
        'key signature': () => [KeySignature(3)],
        'time signature': () =>
            [TimeSignature(numerator: 2, denominator: 2)],
        'clef': () => [Clef(clefType: ClefType.bass)],
        'grace note': () => [
              Note(
                  pitch: const Pitch(step: 'F', octave: 5),
                  duration: const MusicDuration(DurationType.eighth),
                  isGraceNote: true),
            ],
        'clef, key and time signature': () => [
              Clef(clefType: ClefType.bass),
              KeySignature(3),
              TimeSignature(numerator: 2, denominator: 2),
            ],
      };

  for (final MapEntry(key: name, value: make) in downbeatSigns().entries) {
    for (final staff in [0, 1]) {
      test('a $name before the downbeat keeps its distance to it, '
          'staff $staff', () {
        GrandStaffPainter build(bool proportional) {
          List<Measure> part(ClefType clef, String step, int octave,
                  List<MusicalElement> signs) =>
              [
                // Long enough to leave room for every sign on the time grid.
                bar(first: true, clef: clef, [
                  n(step, octave, DurationType.whole),
                ]),
                bar([...signs, ...quarters(step, octave)]),
              ];
          return paint(
            part(ClefType.treble, 'C', 5, staff == 0 ? make() : []),
            part(ClefType.bass, 'C', 3, staff == 1 ? make() : []),
            proportional: proportional,
            width: 4000,
          );
        }

        // The signs of the second bar, and the note they lead into.
        ({List<double> signs, double note, double barline}) downbeat(
            GrandStaffPainter p) {
          final elements = p.alignedSystem(0)[staff];
          final top = p.alignedSystem(0).first;
          final line = top.firstWhere((e) => e.element is Barline);
          final count = make().length;
          final onset = elements
              .firstWhere((e) =>
                  e.element is Note &&
                  !(e.element as Note).isGraceNote &&
                  e.onset == line.onset)
              .position
              .dx;
          final at = elements.indexWhere((e) =>
              e.element is Note &&
              !(e.element as Note).isGraceNote &&
              e.onset == line.onset);
          return (
            signs: [
              for (final e in elements.sublist(at - count, at)) e.position.dx
            ],
            note: onset,
            barline: line.position.dx,
          );
        }

        final on = downbeat(build(true));
        final off = downbeat(build(false));
        // The system did adopt the time grid.
        expect(allXs(build(true)), isNot(allXs(build(false))));
        final thin =
            metadata.getEngravingDefault('thinBarlineThickness', 0.16) * ss;
        for (var i = 0; i < on.signs.length; i++) {
          expect(on.note - on.signs[i], closeTo(off.note - off.signs[i], 0.01),
              reason: 'sign $i to note');
          expect(on.signs[i], greaterThan(on.barline + thin / 2),
              reason: 'sign $i right of the barline');
        }
      });
    }
  }

  /// Barlines that close one bar and open the next on the same onset.
  const pairs = [
    (BarlineType.repeatBackward, BarlineType.repeatForward),
    (BarlineType.double, BarlineType.repeatForward),
    (BarlineType.repeatBackward, BarlineType.single),
    (BarlineType.double, BarlineType.single),
  ];

  for (final (end, start) in pairs) {
    test('back-to-back barlines ${end.name} + ${start.name} keep the time grid',
        () {
      GrandStaffPainter build(bool proportional) {
        List<Measure> part(ClefType clef, int octave) => [
              bar(first: true, clef: clef, [
                n('C', octave, DurationType.whole),
                Barline(type: end),
              ]),
              bar([Barline(type: start), ...quarters('C', octave)]),
            ];
        return paint(part(ClefType.treble, 5), part(ClefType.bass, 3),
            proportional: proportional, width: 4000);
      }

      ({List<double> bars, List<double> notes}) xs(GrandStaffPainter p) => (
            bars: [
              for (final e in p.alignedSystem(0).first)
                if (e.element is Barline) e.position.dx,
            ],
            notes: [
              for (final e in p.alignedSystem(0).first)
                if (e.element is Note) e.position.dx,
            ],
          );

      final on = xs(build(true)), off = xs(build(false));
      // The system did adopt the time grid: a whole note's room is four
      // quarters' room.
      expect(on.notes[1] - on.notes[0],
          closeTo(4 * (on.notes[2] - on.notes[1]), 0.01));
      // The two lines keep their engraved distance.
      expect(on.bars[1] - on.bars[0], closeTo(off.bars[1] - off.bars[0], 0.01));
    });
  }

  /// A sign inside a bar, after the second quarter or before the barline.
  Map<String, MusicalElement Function()> midBarSigns() => {
        'clef': () => Clef(clefType: ClefType.bass),
        'key signature': () => KeySignature(3),
        'time signature': () => TimeSignature(numerator: 2, denominator: 2),
      };

  for (final MapEntry(key: name, value: make) in midBarSigns().entries) {
    for (final (place, at) in [('mid-bar', 2), ('closing the bar', 4)]) {
      test('a $name $place never touches its neighbours, at any width', () {
        for (var width = 700.0; width <= 2000; width += 100) {
          GrandStaffPainter build(bool proportional) {
            final notes = <MusicalElement>[...quarters('C', 5)]
              ..insert(at, make());
            return paint(
              [
                bar(first: true, [n('C', 5, DurationType.whole)]),
                bar(notes),
                bar(quarters('C', 5)),
              ],
              [
                bar(first: true, clef: ClefType.bass, [
                  n('C', 3, DurationType.whole),
                ]),
                bar(quarters('C', 3)),
                bar(quarters('C', 3)),
              ],
              proportional: proportional,
              width: width,
            );
          }

          // Gaps from the sign to the note before it and to what follows.
          (double, double) gaps(GrandStaffPainter p) {
            final staff = p.alignedSystem(0).first;
            final sign = staff.lastIndexWhere((e) =>
                e.element.runtimeType == make().runtimeType);
            return (
              staff[sign].position.dx - staff[sign - 1].position.dx,
              staff[sign + 1].position.dx - staff[sign].position.dx,
            );
          }

          final on = gaps(build(true)), off = gaps(build(false));
          expect(on.$1, greaterThanOrEqualTo(math.min(off.$1, 1.4 * ss) - 1e-6),
              reason: 'note to sign at width $width');
          expect(on.$2, greaterThanOrEqualTo(math.min(off.$2, 2.0 * ss) - 1e-6),
              reason: 'sign to next at width $width');
        }
      });
    }
  }

  // The reaches the painter reserves for arpeggios are a fit to Bravura's
  // metrics, so this reads the raster: a font that breaks the fit fails here.
  test('the painted barline clears the rasterised ornament ink', () async {
    const big = 80.0;
    Staff staff(List<MusicalElement> body) =>
        Staff(measures: [bar(first: true, body)]);
    for (final MapEntry(key: name, value: make)
        in ornamentedDownbeats().entries) {
      // Grace notes and arpeggios carry the font fit, and sit at note height;
      // the rasteriser crops an ornament drawn over this staff.
      if (name.startsWith('mordent')) continue;
      final element = make();
      final image = await rasterise(staff([element]), metadata,
          width: 1600, staffSpace: big);
      final origin = LayoutEngine(staff([element]),
              availableWidth: 1600, staffSpace: big, metadata: metadata)
          .layout()
          .firstWhere((e) => e.element == element)
          .position
          .dx;
      // The leftmost column the ornament adds.
      final bare = make();
      (bare is Note ? bare.ornaments : (bare as Chord).ornaments).clear();
      final without = await rasterise(staff([bare]), metadata,
          width: 1600, staffSpace: big);
      final left = Iterable<int>.generate(image.width).firstWhere(
          (x) => Iterable<int>.generate(image.height)
              .any((y) => image.dark(x, y) && !without.dark(x, y)),
          orElse: () => fail('$name adds no ink'));

      final downbeat = make();
      final top = GrandStaffPainter(
        staffGroup: StaffGroup(bracket: BracketType.brace, staves: [
          Staff(measures: [
            bar(first: true, quarters('C', 5)),
            bar([downbeat, n('G', 5, DurationType.half)]),
          ]),
        ]),
        staffSpace: big,
        metadata: metadata,
        availableWidth: 100000,
        theme: const MusicScoreTheme(),
        proportionalSpacing: true,
        measuresPerSystem: 2,
      ).alignedSystem(0).first;
      final line =
          top.firstWhere((e) => e.element is Barline).position.dx +
              metadata.getEngravingDefault('thinBarlineThickness', 0.16) *
                  big /
                  2;
      final at = top.firstWhere((e) => e.element == downbeat).position.dx;
      expect(at - line, greaterThan(origin - left), reason: name);
    }
  });

}
