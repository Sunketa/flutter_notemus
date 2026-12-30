// lib/src/rendering/grand_staff_painter.dart
//
// Multi-staff rendering for one or more [StaffGroup]s (grand staff, SATB, or a
// full multi-section score). Lays out each staff, aligns them on a shared
// horizontal grid (every MUSICAL ONSET lines up across all staves, not just
// the barlines),
// stacks them vertically, wraps into stacked systems when the music is too wide
// for one line, and draws each group's brace/bracket plus continuous system
// barlines (and cross-staff beams).

import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../core/core.dart';
import '../layout/onset_grid.dart';
import '../layout/layout_engine.dart';
import '../smufl/smufl_metadata_loader.dart';
import '../theme/music_score_theme.dart';
import 'grace_note_geometry.dart';
import 'renderers/bracket_renderer.dart';
import 'renderers/ornament_renderer.dart';
import 'renderers/symbol_and_text_renderer.dart';
import 'staff_coordinate_system.dart';
import 'staff_position_calculator.dart';
import 'staff_renderer.dart';

/// Layout output for one staff in the group.
class _StaffLayout {
  final List<PositionedElement> elements;
  final LayoutEngine engine;
  _StaffLayout(this.elements, this.engine);
}

/// The clef and key signature in force after walking a run of measures.
///
/// This exists because a scan over `Measure.elements` is NOT a scan over the
/// music. ADR-004 deliberately moved mid-measure attribute changes INTO the
/// voices, so a `Clef` written half way through voice 1 of a polyphonic bar
/// lives in `Voice.elements` and is invisible to `Measure.elements`.
///
/// Measured consequence before this class existed (ten polyphonic bars, a
/// bass clef in the middle of voice 1 of bar 3, painter at 400 px, one bar per
/// system): system 2 opened with NO clef at all and systems 3, 4 and 5
/// restated `treble` while the BASS clef was in force — every note from bar 3
/// on was drawn a twelfth out of place, silently.
///
/// [Measure.allElements] yields the measure-level attributes first and then
/// each voice in ascending voice-number order, which is the same order the
/// layout engine consumes, so the LAST clef it yields is the clef that leaves
/// the bar.
class _ClefKeyTracker {
  Clef? clef;
  KeySignature? key;

  /// The meter last declared, carried for the same reason the clef is: a
  /// system that starts at bar `a` does not contain the meter declared at bar
  /// 1, and since ADR-005 action item 8 the layout engine no longer stamps
  /// `Measure.inheritedTimeSignature` onto the caller's bars, so there is
  /// nothing left in the sub-staff to re-derive it from.
  ///
  /// Without this, every wrapped system after the one holding the meter
  /// validated NOTHING: `LayoutEngine` skips capacity validation when it has no
  /// meter, so an over-full bar in system 2..n was silently counted as valid.
  ///
  /// Unlike clef and key this reads `Measure.timeSignature` — the
  /// measure-level `elements` list — because a meter is a bar attribute and
  /// never lives inside a `Voice`; that is also exactly the scan
  /// `LayoutEngine` performs, so the two cannot disagree.
  TimeSignature? timeSignature;

  /// Absorbs one whole measure, voices included.
  void advance(Measure measure) {
    for (final element in measure.allElements) {
      if (element is Clef) {
        clef = element;
      } else if (element is KeySignature) {
        key = element;
      }
    }
    final meter = measure.timeSignature;
    if (meter != null) timeSignature = meter;
  }
}

/// Renders one or more [StaffGroup]s as a unified, vertically-stacked,
/// horizontally-aligned system (a grand staff, an SATB choir, or a full
/// multi-section score). All staves across all groups share one horizontal
/// grid; each group carries its own brace/bracket.
class GrandStaffPainter extends CustomPainter {
  /// The staff groups, top to bottom. A single group is the common grand-staff
  /// case; multiple groups form an orchestral/ensemble score.
  final List<StaffGroup> groups;
  final double staffSpace;
  final SmuflMetadata metadata;
  final MusicScoreTheme theme;
  final double availableWidth;

  /// Spaces each system's notes in proportion to musical time, so a playhead
  /// moving at one constant speed reaches every note as it starts to sound.
  ///
  /// The system keeps its engraved width: its first event and its last anchor
  /// (normally the closing barline) stay where engraving put them, and every
  /// onset in between sits at `x0 + (onset - onset0) * rate`. A barline that
  /// shares its onset with a note or rest is not an anchor: its rightmost drawn
  /// line sits 0.6 staff spaces before that instant.
  ///
  /// A system where one rate would set two note centres on a staff closer
  /// than 1.4 staff spaces, the drawn barline closer than 2.0 after the note
  /// before it on any staff, or a note on any staff closer than 0.6 after the
  /// drawn barline (each never stricter than the engraved gap) keeps engraved
  /// spacing. Accidentals and dots are not measured. Off by default.
  final bool proportionalSpacing;

  /// Fixed number of measures on every system. Null (the default) or a value
  /// below 1 packs each system with as many measures as fit [availableWidth].
  ///
  /// With a fixed count the last system holds the remainder, and a system may
  /// be wider than [availableWidth]: the host reads [contentWidth] and scales
  /// or scrolls. A count at or above the piece's length gives one system.
  final int? measuresPerSystem;

  /// Baseline-to-baseline vertical distance between adjacent staves.
  final double staffGap;

  /// One aligned list of per-staff layouts per system (the group wraps into
  /// systems when it doesn't fit on one line; every staff breaks at the same
  /// measures so barlines line up).
  late final List<List<_StaffLayout>> _systems;

  /// Left padding reserved for the brace/bracket (and group name).
  late final double _bracePad;

  /// All staves across all groups, top to bottom.
  List<Staff> get _allStaves => [for (final g in groups) ...g.staves];

  /// Aligned, positioned elements for one system, per staff (top to bottom).
  ///
  /// Exposed so the shared-time-grid invariant can be checked end to end: two
  /// staves must place events with the same [PositionedElement.onset] at the
  /// same X. Before 2.7.0 they did not — with four quarters against two halves,
  /// beat 3 landed 38 px (more than three staff spaces) apart.
  ///
  /// A cross-staff note is reported on the staff it is PRINTED on, not on the
  /// voice's home staff — otherwise a hit test built from this list misses a
  /// cross-staff notehead by a whole `staffGap`. The unbeamed ones were
  /// already moved at layout time; this relocates the beamed ones, which the
  /// paint pass draws on the target staff but keeps in their home list so the
  /// spanning beam can be drawn from one run.
  @visibleForTesting
  List<List<PositionedElement>> alignedSystem(int systemIndex) =>
      _relocateCrossStaff(
        [for (final layout in _systems[systemIndex]) layout.elements],
        (_) => true,
      );

  /// Number of wrapped systems this painter produced.
  ///
  /// Public because the PDF rasterizer reports it on each page it emits; it was
  /// `@visibleForTesting` when only tests read it.
  int get systemCount => _systems.length;

  /// Y of the top staff's middle line inside a system block.
  double get _baseline0 => staffSpace * 5.0;

  /// Total painted WIDTH, in the same coordinate space as [totalHeight]: the
  /// right edge of the rightmost element of any staff of any system, plus the
  /// brace/bracket gutter the paint pass translates everything by.
  ///
  /// The host widget must size its canvas from this number, exactly as
  /// `MusicScore` sizes itself from [LayoutEngine.contentWidth]. It did not,
  /// and the music was unreachable: measured with one bar of 2000 thirty-second
  /// notes at `availableWidth` 300, the painter's content reached x = 57,436.2
  /// px inside a `CustomPaint` pinned at 300.0 px with no scrollable anywhere
  /// in the tree — about 99.5% of the bar could not be brought on screen.
  ///
  /// The right edge of an element is `dx + width - leftExtent`, not
  /// `dx + width`, for the reason spelled out on [LayoutEngine.contentWidth]:
  /// part of an element's advance (an accidental, a stem-down cluster's
  /// notehead) hangs to the LEFT of `dx` and would otherwise be counted twice.
  late final double contentWidth = _computeContentWidth();

  double _computeContentWidth() {
    var maxRight = 0.0;
    for (final system in _systems) {
      for (final layout in system) {
        for (final positioned in layout.elements) {
          final element = positioned.element;
          // Painted extent, not advance: a flag hangs past the advance on
          // purpose, and a canvas sized to the advance clips the flag of the
          // last note on a system (0.93 staff spaces of it, measured at
          // staffSpace 48).
          final right = positioned.position.dx +
              layout.engine.elementPaintedRightExtent(element);
          if (right > maxRight) maxRight = right;
        }
      }
    }
    return _bracePad + maxRight + staffSpace * 0.5;
  }

  /// Total painted height (all systems stacked), including the headroom the
  /// music actually needs above the top staff and below the bottom one.
  ///
  /// A flat margin cut off high ledger-line notes, boxed rehearsal marks and
  /// multi-verse lyrics; `LayoutEngine.contentTopOverflow` /
  /// `contentBottomOverflow` measure the real reach.
  double get totalHeight =>
      _systems.length * systemBlockHeight +
      staffSpace * 2.0 +
      contentTopInset +
      _contentBottomInset;

  /// Extra space reserved above the first staff. The paint pass shifts the
  /// whole drawing down by this much.
  late final double contentTopInset = _maxOverflow(
    (engine, elements) => engine.contentTopOverflow(elements),
  );

  late final double _contentBottomInset = _maxOverflow(
    (engine, elements) => engine.contentBottomOverflow(elements),
  );

  double _maxOverflow(
    double Function(LayoutEngine, List<PositionedElement>) measure,
  ) {
    var worst = 0.0;
    for (final system in _systems) {
      for (final layout in system) {
        final value = measure(layout.engine, layout.elements);
        if (value > worst) worst = value;
      }
    }
    return worst;
  }

  /// Baseline-to-baseline distance between the tops of consecutive systems.
  double get systemBlockHeight =>
      (_allStaves.length - 1) * staffGap +
      staffSpace * 4.0 + // bottom staff lower half + margin
      staffSpace * 6.0; // inter-system gap

  GrandStaffPainter({
    StaffGroup? staffGroup,
    List<StaffGroup>? groups,
    required this.staffSpace,
    required this.metadata,
    required this.theme,
    required this.availableWidth,
    double? staffGap,
    this.proportionalSpacing = false,
    this.measuresPerSystem,
  })  : assert(staffGroup != null || groups != null,
            'Provide either staffGroup or groups'),
        groups = groups ?? [staffGroup!],
        staffGap = staffGap ?? staffSpace * 11.0 {
    _bracePad = staffSpace * 2.2;
    final ranges = _computeSystemRanges();
    _systems = [
      for (final range in ranges) _layoutSystem(range.start, range.end),
    ];
  }

  /// Lays out + aligns one system's measures (inclusive [a]..[b]) across staves.
  List<_StaffLayout> _layoutSystem(int a, int b) {
    final layouts = [
      for (final staff in _allStaves)
        _layoutSubStaff(
          _systemStaff(staff, a, b),
          measureOffset: a,
          // Only the system that holds the staff's last measure ends the
          // music; every other system closes on an ordinary barline.
          finalBarline: b >= staff.measures.length - 1,
        ),
    ];
    _alignStaves(layouts);
    // An UNBEAMED cross-staff note is moved onto the staff it was sent to, so
    // the ordinary staff renderer draws it there with its stem, flag, ledger
    // lines and accidental. Beamed cross-staff groups keep their home list —
    // `_drawCrossStaffBeams` needs the whole run in one place to draw the beam
    // that spans the two staves — and are relocated for REPORTING only, in
    // [alignedSystem].
    // ADR-005: the beam decision is a VALUE on the engine, not a field on the
    // note. `note.beam` alone carries only the AUTHOR's hint, and the engine
    // stopped writing its own answer back into the model in 2.7.2 — so reading
    // the field here classified every automatically beamed note as UNBEAMED
    // and relocated it out of its own beam group, which left
    // `_crossStaffGroups` with nothing to draw. MEASURED on four quavers with
    // the middle two carrying `crossStaffMove: 1`: the model read
    // `[null, null, null, null]` while `engine.beamOf` read
    // `[start, end, start, end]`, and `alignedSystem(0)` reported the two
    // beamed notes on the DESTINATION staff instead of keeping the run whole
    // on the home staff. Every cross-staff beam in the package was silently
    // not drawn.
    final relocated = _relocateCrossStaff(
      [for (final l in layouts) l.elements],
      (note) => _effectiveBeam(layouts, note) == null,
    );
    for (var i = 0; i < layouts.length; i++) {
      layouts[i] = _StaffLayout(relocated[i], layouts[i].engine);
    }
    return layouts;
  }

  /// The beam [LayoutEngine] resolved for [note], searched across every
  /// sub-staff layout of one system.
  ///
  /// A cross-staff note is laid out by the engine of its HOME staff, but the
  /// caller does not always know which staff that is (the relocation predicate
  /// runs over the flattened element lists of the whole system), so this asks
  /// each engine in turn. `beamOf` falls back to the author's `Note.beam` hint
  /// when the engine made no decision, so an engine that never saw this note
  /// returns null and the search moves on.
  static BeamType? _effectiveBeam(List<_StaffLayout> layouts, Note note) {
    for (final layout in layouts) {
      final beam = layout.engine.beamOf(note);
      if (beam != null) return beam;
    }
    return null;
  }

  /// Moves every cross-staff note that [shouldMove] accepts out of its home
  /// staff's list and into the list of the staff it is actually PRINTED on,
  /// re-deriving its Y from the destination staff's clef.
  ///
  /// `crossStaffMove` used to be honoured only inside beamed groups, and only
  /// at paint time. Measured: a quarter note with `crossStaffMove: 1` stayed
  /// at its home baseline (dy 90.0 on the top staff) instead of appearing on
  /// the staff below, and even for the beamed notes — which the paint pass did
  /// move — [alignedSystem], and therefore every hit test built on it, still
  /// reported the home staff. Doing the move on the element lists fixes both
  /// at once: what is drawn and what is reported come from the same list.
  List<List<PositionedElement>> _relocateCrossStaff(
    List<List<PositionedElement>> lists,
    bool Function(Note) shouldMove,
  ) {
    if (lists.length < 2) return lists;

    final kept = [for (var i = 0; i < lists.length; i++) <PositionedElement>[]];
    final moved = <({int target, PositionedElement pe})>[];
    for (var home = 0; home < lists.length; home++) {
      for (final pe in lists[home]) {
        final e = pe.element;
        if (e is Note && e.crossStaffMove != 0 && shouldMove(e)) {
          final target =
              (home + e.crossStaffMove).clamp(0, lists.length - 1);
          if (target != home) {
            moved.add((target: target, pe: pe));
            continue;
          }
        }
        kept[home].add(pe);
      }
    }
    if (moved.isEmpty) return lists;

    for (final entry in moved) {
      final note = entry.pe.element as Note;
      final pos = StaffPositionCalculator.calculate(
        note.pitch,
        // The clef IN FORCE at that point of the destination staff, not its
        // first clef: a destination staff that changes clef mid-system would
        // otherwise place every later cross-staff note by the opening clef.
        _clefAtX(kept[entry.target], entry.pe.position.dx),
        extraOctaveShift: _octaveShiftOf(note),
      );
      final y = _baseline0 - pos * staffSpace * 0.5;
      _insertByX(
        kept[entry.target],
        entry.pe.movedTo(Offset(entry.pe.position.dx, y)),
      );
    }
    return kept;
  }

  /// Inserts [pe] after everything already at or before its X, so the list
  /// keeps reading left to right and the note lands BEHIND a clef sharing its
  /// X rather than in front of it (the renderer tracks the clef by list
  /// order). On a polyphonic destination staff, whose list is voice 1 then
  /// voice 2 and therefore not monotonic in X, this puts the note at the end
  /// of the last voice it fits into — still after the attributes that govern
  /// it, which is all the renderer needs.
  static void _insertByX(List<PositionedElement> list, PositionedElement pe) {
    var i = list.length;
    while (i > 0 && list[i - 1].position.dx > pe.position.dx) {
      i--;
    }
    list.insert(i, pe);
  }

  /// The clef in force at [x] on the staff described by [elements], i.e. the
  /// rightmost clef printed at or before that point. Treble when the staff
  /// states none (the engine's own default).
  ///
  /// The list is NOT scanned to the first clef past [x] and stopped there: a
  /// polyphonic staff emits all of voice 1 and then all of voice 2, so its X
  /// is not monotonic in list order and an early exit would miss the clef a
  /// later voice carries.
  static Clef _clefAtX(List<PositionedElement> elements, double x) {
    Clef? found;
    var foundX = double.negativeInfinity;
    for (final pe in elements) {
      final e = pe.element;
      if (e is! Clef) continue;
      if (pe.position.dx > x + 1e-6) continue;
      if (pe.position.dx >= foundX) {
        found = e;
        foundX = pe.position.dx;
      }
    }
    return found ?? Clef(clefType: ClefType.treble);
  }

  _StaffLayout _layoutSubStaff(
    Staff staff, {
    int measureOffset = 0,
    bool finalBarline = true,
  }) {
    final engine = LayoutEngine(
      staff,
      // Very wide so a system never wraps internally — breaks are decided here.
      availableWidth: (availableWidth - _bracePad) * 1000,
      staffSpace: staffSpace,
      metadata: metadata,
      // Indices restart at 0 inside a system's sub-staff; this restores the
      // absolute bar number without touching the caller's Measure objects.
      measureNumberOffset: measureOffset,
      finalBarline: finalBarline,
    );
    final result = engine.layoutWithSignature();
    return _StaffLayout(result.elements, engine);
  }

  /// Builds a sub-[Staff] holding measures [a]..[b] of [staff]; for a system
  /// that doesn't start the piece, the prevailing clef and key are restated at
  /// the start (Gould/Verovio).
  Staff _systemStaff(Staff staff, int a, int b) {
    // Walk the music, not just the bar-level attribute list: a mid-measure
    // clef change lives inside a VOICE (ADR-004) and `Measure.elements` cannot
    // see it. See [_ClefKeyTracker] for the measured damage that caused.
    final prevailing = _ClefKeyTracker();
    for (var i = 0; i < a && i < staff.measures.length; i++) {
      prevailing.advance(staff.measures[i]);
    }
    final measures = <Measure>[];
    for (var i = a; i <= b && i < staff.measures.length; i++) {
      final orig = staff.measures[i];
      if (i == a && a > 0) {
        measures.add(_restated(
          orig,
          clef: prevailing.clef,
          key: prevailing.key,
          inheritedMeter: prevailing.timeSignature,
        ));
      } else {
        measures.add(orig);
      }
    }
    return Staff(measures: measures, lineCount: staff.lineCount);
  }

  /// A copy of [orig] with the prevailing [clef] and [key] restated in front,
  /// and the prevailing [inheritedMeter] carried onto it.
  ///
  /// Five things this must get right, all of which some previous version got
  /// wrong:
  ///
  /// 1. **It must not validate.** It used to copy with `Measure.add`, which
  ///    checks bar capacity and throws [MeasureCapacityException]. Importers
  ///    legitimately produce over-full bars — `Measure.elements`' own dartdoc
  ///    says so — and an over-full bar that happened to land first in a wrapped
  ///    system took the whole widget down from this painter's CONSTRUCTOR.
  ///    Validating imported music is the importer's job, not the painter's.
  ///
  /// 2. **It must carry the measure's configuration over.** A fresh `Measure()`
  ///    silently reset `autoBeaming`, `beamingMode`, `manualBeamGroups` and
  ///    `number`, so an author who turned auto-beaming off saw it honoured in
  ///    the first system and quietly overridden in every wrapped one.
  ///
  /// 3. **It must preserve polyphony.** For a [MultiVoiceMeasure] the old copy
  ///    walked `orig.elements` only, which holds the bar's system elements —
  ///    every voice, and therefore every note, was dropped.
  ///
  /// 4. **"Already has a clef" means AT THE HEAD, not anywhere in the bar.**
  ///    The suppression test used to be `orig.allElements.any((e) => e is
  ///    Clef)`, so a bar whose only clef was a MID-measure change suppressed
  ///    the restatement it still needed in front. Measured: the system that
  ///    opened on such a bar printed no clef at all until its mid-bar change.
  ///
  /// 5. **It must carry the meter the system inherits.** The sub-`Staff` starts
  ///    at bar `a`, so a meter declared before `a` is not in it and the
  ///    sub-layout cannot re-derive it — and since ADR-005 action item 8 there
  ///    is no longer a value stamped on `orig` to borrow either. Passing it as
  ///    [inheritedMeter] restores what the engine used to leave behind, on a
  ///    measure THIS PAINTER OWNS rather than on the caller's. `orig`'s own
  ///    field still wins when it has one, so an author's opt-in is never
  ///    overwritten.
  Measure _restated(
    Measure orig, {
    Clef? clef,
    KeySignature? key,
    TimeSignature? inheritedMeter,
  }) {
    final hasClef = _statesAtHead(orig, (e) => e is Clef);
    final hasKey = _statesAtHead(orig, (e) => e is KeySignature);

    final restated = <MusicalElement>[
      if (!hasClef && clef != null) clef,
      if (!hasKey && key != null && key.count != 0) key,
    ];

    if (orig is MultiVoiceMeasure) {
      final copy = MultiVoiceMeasure()
        ..autoBeaming = orig.autoBeaming
        ..beamingMode = orig.beamingMode
        ..manualBeamGroups = orig.manualBeamGroups
        ..inheritedTimeSignature = orig.inheritedTimeSignature ?? inheritedMeter
        ..number = orig.number;
      copy.elements.addAll(restated);
      copy.elements.addAll(orig.elements);
      for (final voice in orig.sortedVoices) {
        copy.addVoice(voice);
      }
      return copy;
    }

    final copy = Measure(
      autoBeaming: orig.autoBeaming,
      beamingMode: orig.beamingMode,
      manualBeamGroups: orig.manualBeamGroups,
      inheritedTimeSignature: orig.inheritedTimeSignature ?? inheritedMeter,
      number: orig.number,
    );
    copy.elements.addAll(restated);
    copy.elements.addAll(orig.elements);
    return copy;
  }

  /// Whether [orig] states a matching attribute IN FRONT of its first
  /// rhythmic event, i.e. at the bar's head where a system restatement would
  /// go. A clef that appears after a note is a mid-measure CHANGE and says
  /// nothing about what the bar opens with.
  static bool _statesAtHead(
    Measure orig,
    bool Function(MusicalElement) matches,
  ) {
    for (final element in orig.allElements) {
      if (matches(element)) return true;
      if (element is Note ||
          element is Rest ||
          element is Chord ||
          element is Tuplet) {
        return false;
      }
    }
    return false;
  }

  /// Per-measure widths laid out unwrapped, used to decide shared breaks.
  List<double> _measureWidths(Staff staff) {
    final engine = LayoutEngine(
      staff,
      availableWidth: 1000000,
      staffSpace: staffSpace,
      metadata: metadata,
    );
    final els = engine.layout();
    final widths = <double>[];
    var prev = 0.0;
    for (final pe in els) {
      if (pe.element is Barline) {
        widths.add(pe.position.dx - prev);
        prev = pe.position.dx;
      }
    }
    return widths;
  }

  /// Greedy system breaks shared by all staves: pack measures (by their widest
  /// per-staff width) into lines no wider than the usable width.
  List<({int start, int end})> _computeSystemRanges() {
    final nMeasures = _allStaves
        .map((s) => s.measures.length)
        .fold<int>(0, (a, b) => a > b ? a : b);
    if (nMeasures == 0) return [(start: 0, end: 0)];

    final perSystem = measuresPerSystem;
    if (perSystem != null && perSystem > 0) {
      return [
        for (var start = 0; start < nMeasures; start += perSystem)
          (
            start: start,
            end: start + perSystem > nMeasures
                ? nMeasures - 1
                : start + perSystem - 1,
          ),
      ];
    }

    final widths = List<double>.filled(nMeasures, 0);
    for (final staff in _allStaves) {
      final w = _measureWidths(staff);
      for (var i = 0; i < w.length && i < nMeasures; i++) {
        if (w[i] > widths[i]) widths[i] = w[i];
      }
    }

    final usable = (availableWidth - _bracePad) - staffSpace * 1.0;
    final lead = staffSpace * 4.0; // restated clef+key allowance per new system
    final ranges = <({int start, int end})>[];
    var start = 0;
    var running = 0.0;
    for (var i = 0; i < nMeasures; i++) {
      final w = widths[i];
      if (i > start && running + w > usable) {
        ranges.add((start: start, end: i - 1));
        start = i;
        running = lead + w;
      } else {
        running += w + (i == start && start > 0 ? lead : 0);
      }
    }
    ranges.add((start: start, end: nMeasures - 1));
    return ranges;
  }

  // --- Horizontal alignment -------------------------------------------------

  /// Per-staff mapping from MUSICAL ONSET to X.
  ///
  /// Onsets are whole-note offsets from the start of the (sub-)staff, carried
  /// on every [PositionedElement] by the layout engine. When two staves have an
  /// event at the same onset, those events are simultaneous and MUST share an
  /// X — that is the whole point of a system.
  ///
  /// With [barlinesYieldToNotes], a barline is dropped as an anchor wherever a
  /// non-barline event shares its onset (see [proportionalSpacing]).
  List<({double onset, double x})> _onsetAnchorsOf(
    List<PositionedElement> elements, {
    bool barlinesYieldToNotes = false,
  }) {
    final byOnset = <double, double>{};
    final barlineOnly = <double>{};
    for (final pe in elements) {
      final e = pe.element;
      // A GRACE note is deliberately excluded. A grace note has zero musical
      // duration, so it shares the onset of the note it ornaments, and it is
      // printed to that note's LEFT — so as an anchor it dragged the whole
      // instant backwards on the staff that carries the ornament. Measured on
      // a grand staff whose top part had a grace note and whose bottom part
      // did not: onset 0.250 anchored at 172.99 on the top staff (the grace)
      // against 172.99 on the bottom, which put the two REAL notes of that
      // beat 43.32 px apart (216.31 vs 172.99) — the ornament was aligned with
      // the other part instead of the note it belongs to. The main note is the
      // musical instant; the grace rides in front of it and is carried along
      // by the piecewise-linear remap below.
      if (!_isEvent(e) && e is! Barline) continue;
      // Quantise so floating-point noise never splits one musical instant.
      //
      // The grid is 1/8192 of a whole note. It used to be 1/1024, which is the
      // value of a 1024th note, so a 2048th note advanced the onset by HALF a
      // grid step and consecutive 2048ths collapsed onto the same key: sixteen
      // distinct onsets produced nine keys. 8192 resolves every duration the
      // model can express (down to 1/2048) with a factor of four to spare for
      // nested-tuplet arithmetic.
      final key = _onsetKey(pe.onset);
      if (barlinesYieldToNotes) {
        final current = byOnset[key];
        if (e is Barline) {
          if (current != null && !barlineOnly.contains(key)) continue;
          if (current == null || pe.position.dx < current) {
            byOnset[key] = pe.position.dx;
            barlineOnly.add(key);
          }
        } else if (current == null ||
            barlineOnly.remove(key) ||
            pe.position.dx < current) {
          byOnset[key] = pe.position.dx;
        }
        continue;
      }
      final current = byOnset[key];
      if (current == null || pe.position.dx < current) {
        byOnset[key] = pe.position.dx;
      }
    }
    final keys = byOnset.keys.toList()..sort();
    return [for (final k in keys) (onset: k, x: byOnset[k]!)];
  }

  /// A note, chord, tuplet or rest: something that sounds (or is silent) for a
  /// time. Grace notes take none.
  static bool _isEvent(MusicalElement e) =>
      (e is Note && !e.isGraceNote) || e is Rest || e is Chord || e is Tuplet;

  static double _onsetKey(double onset) =>
      (onset * kOnsetGrid).round() / kOnsetGrid;

  /// X this staff would use for [onset], interpolating between its own anchors.
  double _xAtOnset(List<({double onset, double x})> anchors, double onset) {
    if (anchors.isEmpty) return 0.0;
    if (onset <= anchors.first.onset) return anchors.first.x;
    if (onset >= anchors.last.onset) return anchors.last.x;
    for (var i = 0; i < anchors.length - 1; i++) {
      final lo = anchors[i];
      final hi = anchors[i + 1];
      if (onset < lo.onset || onset > hi.onset) continue;
      final span = hi.onset - lo.onset;
      if (span.abs() < 1e-9) return lo.x;
      return lo.x + (hi.x - lo.x) * ((onset - lo.onset) / span);
    }
    return anchors.last.x;
  }

  /// The engraved shared grid for [perStaff]: the union of onsets, and for
  /// each the X built from the widest step any staff needs. Null when no staff
  /// has an anchor.
  ({List<double> onsets, List<double> shared})? _engravedGrid(
    List<List<({double onset, double x})>> perStaff,
  ) {
    // Union of every onset on any staff of this system.
    final onsetSet = <double>{};
    for (final anchors in perStaff) {
      for (final a in anchors) {
        onsetSet.add(a.onset);
      }
    }
    final onsets = onsetSet.toList()..sort();
    if (onsets.isEmpty) return null;

    // Shared grid, built from the widest STEP any staff needs between
    // consecutive onsets — not from the widest absolute position at each one.
    //
    // Taking the max of absolute X is only correct when every staff has an
    // anchor at every onset. When it does not, `_xAtOnset` INTERPOLATES, and
    // interpolation is where the spacing went. Measured on the ensemble page:
    // four quarters alone space at 61 / 61 / 60 px, and the same four beside a
    // piano triplet collapsed to 118 / 28 / 35 while the system stayed exactly
    // as wide (182 px -> 181 px) despite gaining three columns. The triplet's
    // extra room was being taken out of the beats that followed it.
    //
    // The reason is that absolute-max moves an onset right without moving
    // anything after it: the choir's beat 2 was pulled from 187 to 245 to meet
    // the piano, while its beat 3 stayed at 248 — so a whole crotchet of music
    // was left with 3 px to live in.
    //
    // Stepping the grid instead asks each staff a question it can actually
    // answer: "how much room do YOU need between these two instants?" The
    // answer is the widest of those, accumulated. A staff whose anchors have
    // not started or have already ended contributes 0, which is right — it
    // needs no room there. Ordering is still guaranteed, because every step is
    // non-negative on a staff's own monotonic X.
    final shared = <double>[];
    var first = double.negativeInfinity;
    for (var s = 0; s < perStaff.length; s++) {
      if (perStaff[s].isEmpty) continue;
      final x = _xAtOnset(perStaff[s], onsets.first);
      if (x > first) first = x;
    }
    shared.add(first.isFinite ? first : 0.0);

    for (var k = 1; k < onsets.length; k++) {
      var widestStep = 0.0;
      for (var s = 0; s < perStaff.length; s++) {
        if (perStaff[s].isEmpty) continue;
        final step = _xAtOnset(perStaff[s], onsets[k]) -
            _xAtOnset(perStaff[s], onsets[k - 1]);
        if (step > widestStep) widestStep = step;
      }
      shared.add(shared[k - 1] + widestStep);
    }
    return (onsets: onsets, shared: shared);
  }

  /// [engraved] respaced so X is linear in onset between its first and last
  /// entries, keeping the system's engraved width (see [proportionalSpacing]).
  /// Null when there is no time span to spread over.
  ({List<double> onsets, List<double> shared})? _proportionalGrid(
    ({List<double> onsets, List<double> shared}) engraved,
  ) {
    final onsets = engraved.onsets;
    final eng = engraved.shared;
    if (onsets.length < 2) return null;
    final duration = onsets.last - onsets.first;
    final width = eng.last - eng.first;
    if (duration <= 0 || width <= 0) return null;
    final rate = width / duration;
    return (
      onsets: onsets,
      shared: [for (final t in onsets) eng.first + (t - onsets.first) * rate],
    );
  }

  /// Where each element goes on the proportional [grid], built from each
  /// staff's [timed] anchors.
  ///
  /// A barline that shares its onset with an event on any staff is placed from
  /// its musical time: interpolating it between the neighbouring anchors'
  /// engraved x puts it inside the preceding bar when those are whole bar rests
  /// (AB#7110). Its rightmost line stops [_kAfterBarline] short of
  /// that time's x, and at least a thin barline's width clear of ink on any
  /// staff that reaches further left (an accidental or a centred rest), because
  /// one line crosses every staff. Of several barlines on one onset (the end
  /// of a bar and a start repeat) the last is placed this way and the others
  /// keep their engraved distance to it.
  ///
  /// A sign or grace note before a downbeat keeps its engraved distance to it
  /// (see [_signsBeforeDownbeats]). Everything else that takes no time (a
  /// dynamic) stays between the two barlines it was engraved between, its ink
  /// clear of the first.
  double Function(int staff, PositionedElement pe) _timedPlacement(
    List<_StaffLayout> layouts,
    List<List<({double onset, double x})>> timed,
    ({List<double> onsets, List<double> shared}) grid,
    double Function(int staff, double x) engravedX,
  ) {
    final remaps = [
      for (final anchors in timed)
        anchors.isEmpty ? null : _remapper(anchors, grid),
    ];
    // The union over every staff, as with [leftExtents] below: the line painted
    // is staff 0's, but it spans them all, so it must clear a downbeat that only
    // another staff has.
    final anyEventOnset = {
      for (final l in layouts)
        for (final pe in l.elements)
          if (_isEvent(pe.element)) _onsetKey(pe.onset),
    };
    final leftExtents = <double, double>{};
    final leadsInto = Map<PositionedElement, PositionedElement>.identity();
    for (final layout in layouts) {
      leadsInto.addAll(_signsBeforeDownbeats(layout.elements));
      for (final pe in layout.elements) {
        final note = leadsInto[pe];
        if (note != null) {
          // The sign keeps its engraved distance to the note, so the barline
          // has to clear that much more.
          final extent = note.position.dx -
              pe.position.dx +
              layout.engine.elementLeftExtent(pe.element);
          final key = _onsetKey(pe.onset);
          if (extent > (leftExtents[key] ?? 0.0)) leftExtents[key] = extent;
        }
        if (!_isEvent(pe.element)) continue;
        final extent = [
          layout.engine.elementLeftExtent(pe.element),
          _ornamentLeftInk(pe.element, layout.engine),
          _prefixOrnamentLeftInk(pe.element, layout.engine),
        ].reduce(math.max);
        final key = _onsetKey(pe.onset);
        if (extent > (leftExtents[key] ?? 0.0)) leftExtents[key] = extent;
      }
    }
    final barlines = [
      for (final l in layouts)
        [
          for (final pe in l.elements)
            if (pe.element is Barline) pe,
        ],
    ];
    final lastBarAt = [
      for (final bars in barlines)
        {for (final bar in bars) _onsetKey(bar.onset): bar},
    ];
    final rate = (grid.shared.last - grid.shared.first) /
        (grid.onsets.last - grid.onsets.first);
    // Ink flush against a barline reads as struck through, so keep one thin
    // barline's thickness of clear space.
    final thin = metadata.getEngravingDefault('thinBarlineThickness', 0.16) *
        staffSpace;

    double remapped(int s, PositionedElement pe) =>
        remaps[s]?.call(pe.position.dx) ?? pe.position.dx;

    double barlineX(int s, PositionedElement pe) {
      final key = _onsetKey(pe.onset);
      if (!anyEventOnset.contains(key)) return remapped(s, pe);
      final last = lastBarAt[s][key]!;
      if (!identical(last, pe)) {
        return barlineX(s, last) -
            (engravedX(s, last.position.dx) - engravedX(s, pe.position.dx));
      }
      // The margin is measured to the note origin, so ink reaching left of the
      // origin already sits inside it; adding the two pays for the space twice.
      final clearance = math.max(
          _kAfterBarline * staffSpace, (leftExtents[key] ?? 0.0) + thin);
      return grid.shared.first +
          (pe.onset - grid.onsets.first) * rate -
          clearance -
          _barlineRightExtent((pe.element as Barline).type);
    }

    return (s, pe) {
      final element = pe.element;
      if (element is Barline) return barlineX(s, pe);
      var x = remapped(s, pe);
      if (_isEvent(element)) return x;
      final note = leadsInto[pe];
      if (note != null) {
        return remapped(s, note) - (note.position.dx - pe.position.dx);
      }
      final ink = _centredInk(element);
      PositionedElement? previous;
      for (final bar in barlines[s]) {
        if (bar.position.dx > pe.position.dx) {
          final limit = barlineX(s, bar) - thin / 2 - thin - ink.right;
          if (x > limit) x = limit;
          break;
        }
        previous = bar;
      }
      if (previous != null) {
        final limit = barlineX(s, previous) +
            _barlineRightExtent((previous.element as Barline).type) +
            thin +
            ink.left;
        if (x < limit) x = limit;
      }
      return x;
    };
  }

  /// The key signatures, time signatures, clefs and grace notes engraved
  /// between a barline and its downbeat, each mapped to the event it leads
  /// into. They take no time, so the time grid gives them no room of their own.
  Map<PositionedElement, PositionedElement> _signsBeforeDownbeats(
    List<PositionedElement> elements,
  ) {
    final leads = Map<PositionedElement, PositionedElement>.identity();
    final pending = <PositionedElement>[];
    var afterBarline = false;
    for (final pe in elements) {
      final e = pe.element;
      if (e is Barline) {
        afterBarline = true;
        pending.clear();
      } else if (_isEvent(e)) {
        for (final sign in pending) {
          if (_onsetKey(sign.onset) == _onsetKey(pe.onset)) leads[sign] = pe;
        }
        pending.clear();
        afterBarline = false;
      } else if (afterBarline &&
          (_isSign(e) || (e is Note && e.isGraceNote))) {
        pending.add(pe);
      }
    }
    return leads;
  }

  /// How far the ornaments centred over [element] reach left of its origin.
  /// They are centred on the notehead, or the middle of a chord's noteheads (on
  /// the origin itself for a rest), so a wide one such as a fermata starts
  /// before the note it belongs to, which [LayoutEngine.elementLeftExtent] does
  /// not count. Grace notes and arpeggios are written before the note instead:
  /// see [_prefixOrnamentLeftInk].
  double _ornamentLeftInk(MusicalElement element, LayoutEngine engine) {
    final List<Ornament> ornaments;
    DurationType? head;
    var size = OrnamentRenderer.noteOrnamentScale;
    var clusterMid = 0.0;
    if (element is Note) {
      ornaments = element.ornaments;
      head = element.duration.type;
    } else if (element is Chord) {
      ornaments = element.ornaments;
      head = element.duration.type;
      size = OrnamentRenderer.chordOrnamentScale;
      clusterMid = engine.chordClusterOffsets(element).mid;
    } else if (element is Rest) {
      ornaments = element.ornaments;
    } else {
      return 0.0;
    }
    final headCentre = head == null ? 0.0 : _headCentre(head);
    var left = 0.0;
    for (final ornament in ornaments) {
      if (ornament.type == OrnamentType.arpeggio ||
          ornament.type == OrnamentType.grace ||
          ornament.type == OrnamentType.acciaccatura ||
          ornament.type == OrnamentType.appoggiaturaUp ||
          ornament.type == OrnamentType.appoggiaturaDown) {
        continue;
      }
      final name = OrnamentRenderer.ornamentGlyphName(ornament.type);
      if (name == null) continue;
      final box = metadata.getGlyphInfo(name)?.boundingBox;
      if (box == null) continue;
      // The renderer offsets by the unscaled bbox centre, then paints at
      // [size].
      final ink =
          (box.centerX - box.bBoxSwX * size - headCentre) * staffSpace -
              clusterMid;
      if (ink > left) left = ink;
    }
    return left;
  }

  /// The centre of [head]'s notehead right of its origin, in staff spaces.
  double _headCentre(DurationType head) =>
      metadata.getGlyphInfo(head.glyphName)?.boundingBox?.centerX ?? 0.0;

  /// How far the grace note or arpeggio written before [element] reaches left
  /// of its origin, or 0.0 when it has neither.
  double _prefixOrnamentLeftInk(MusicalElement element, LayoutEngine engine) {
    final List<Ornament> ornaments;
    final DurationType head;
    final bool hasAccidental;
    // Where the renderer anchors each, from the element's origin.
    final double graceAnchor;
    final double arpeggioAnchor;
    if (element is Note) {
      ornaments = element.ornaments;
      head = element.duration.type;
      // The renderer's test for the wider lead, which is not the layout's test
      // for drawing an accidental.
      hasAccidental = element.pitch.accidentalType != null;
      graceAnchor = arpeggioAnchor = _headCentre(head) * staffSpace;
    } else if (element is Chord) {
      ornaments = element.ornaments;
      head = element.duration.type;
      hasAccidental =
          element.notes.any((n) => n.pitch.accidentalType != null);
      final cluster = engine.chordClusterOffsets(element);
      graceAnchor = _headCentre(head) * staffSpace + cluster.mid;
      arpeggioAnchor = cluster.min;
    } else {
      return 0.0;
    }
    var left = 0.0;
    final graceName = resolveGraceGlyphNameFromOrnaments(ornaments);
    final grace = graceName == null
        ? null
        : metadata.getGlyphInfo(graceName)?.boundingBox;
    if (grace != null) {
      // The renderer centres the glyph using the full staff space, while its
      // ink is painted at [graceGlyphScale], hence the two scales.
      left = math.max(
          left,
          graceLead(hasAccidental: hasAccidental, staffSpace: staffSpace) +
              (grace.centerX - grace.bBoxSwX * graceGlyphScale) * staffSpace -
              graceAnchor);
    }
    if (ornaments.any((o) => o.type == OrnamentType.arpeggio)) {
      left = math.max(
          left,
          OrnamentRenderer.arpeggioLeftReach(metadata) * staffSpace -
              arpeggioAnchor);
    }
    return left;
  }

  /// How far the ink of [element] reaches either side of its x when it is a
  /// dynamic glyph, which is drawn centred on it. Zero for anything else.
  ({double left, double right}) _centredInk(MusicalElement element) {
    final name = element is Dynamic && !element.isHairpin
        ? SymbolAndTextRenderer.dynamicGlyphName(element.type)
        : null;
    final box =
        name == null ? null : metadata.getGlyphInfo(name)?.boundingBox;
    if (box == null) return (left: 0.0, right: 0.0);
    final half = (metadata.getGlyphAdvanceWidth(name!) ?? box.width) / 2;
    return (
      left: (half - box.bBoxSwX) * staffSpace,
      right: (box.bBoxNeX - half) * staffSpace,
    );
  }

  /// Whether [place] keeps every staff's ink clear, after the margins web's
  /// time ruler uses (AB#5394): note centres on one staff at least
  /// [_kMinNoteGap] apart, and on every staff at least [_kBeforeBarline]
  /// between a note and the barline after it and [_kAfterBarline] between a
  /// barline and the note after it.
  ///
  /// The barlines measured are the ones painted: the first staff's (see
  /// [_paintedBarlines]), which span every staff. A staff's own barlines are
  /// never ink. The gap before a barline ends at its first line, and the gap
  /// after it starts at its rightmost line.
  ///
  /// A clef, key or time signature written inside a bar must also stay clear of
  /// what is on either side of it (see [_signsClear]).
  ///
  /// A gap engraving itself made smaller is held only to its engraved width, so
  /// this check is never stricter than engraving. A barline gap can span two
  /// staves, whose own X are not comparable, so its engraved width is read from
  /// [engravedX]: the engraved shared grid.
  bool _clears(
    List<_StaffLayout> layouts,
    double Function(int staff, PositionedElement pe) place,
    double Function(int staff, double x) engravedX,
  ) {
    final drawnBarlines = [
      for (final pe in _paintedBarlines(layouts)) (staff: 0, pe: pe),
    ];
    for (var s = 0; s < layouts.length; s++) {
      final items = [
        ...drawnBarlines,
        for (final pe in layouts[s].elements)
          if (_isEvent(pe.element)) (staff: s, pe: pe),
      ]..sort((x, y) => engravedX(x.staff, x.pe.position.dx)
          .compareTo(engravedX(y.staff, y.pe.position.dx)));
      for (var i = 1; i < items.length; i++) {
        final prev = items[i - 1], cur = items[i];
        final prevBar = prev.pe.element is Barline;
        final curBar = cur.pe.element is Barline;
        if (!prevBar &&
            !curBar &&
            (cur.pe.onset - prev.pe.onset).abs() < 1e-9) {
          continue; // simultaneous voices share an x by design
        }
        final need = curBar
            ? _kBeforeBarline
            : prevBar
                ? _kAfterBarline
                : _kMinNoteGap;
        final extent = prevBar
            ? _barlineRightExtent((prev.pe.element as Barline).type)
            : 0.0;
        final engraved = (prevBar || curBar
                ? engravedX(cur.staff, cur.pe.position.dx) -
                    engravedX(prev.staff, prev.pe.position.dx)
                : cur.pe.position.dx - prev.pe.position.dx) -
            extent;
        final gap = place(cur.staff, cur.pe) - place(prev.staff, prev.pe) - extent;
        final floor = need * staffSpace;
        if (gap + 1e-6 < (engraved < floor ? engraved : floor)) return false;
      }
    }
    return _signsClear(layouts, place, engravedX);
  }

  /// Whether every clef, key and time signature written after a note keeps
  /// [_kMinNoteGap] after it, and its own width before the note or barline
  /// that follows. They take no time, so the time grid gives them no room. A
  /// sign before a downbeat is left out: it keeps its engraved distance to the
  /// note (see [_signsBeforeDownbeats]). As in [_clears], no gap is held to
  /// more than its engraved width.
  bool _signsClear(
    List<_StaffLayout> layouts,
    double Function(int staff, PositionedElement pe) place,
    double Function(int staff, double x) engravedX,
  ) {
    for (var s = 0; s < layouts.length; s++) {
      final engine = layouts[s].engine;
      final leadsInto = _signsBeforeDownbeats(layouts[s].elements);
      final items = [
        for (final pe in _paintedBarlines(layouts)) (staff: 0, pe: pe),
        for (final pe in layouts[s].elements)
          if (_isEvent(pe.element) ||
              (_isSign(pe.element) && !leadsInto.containsKey(pe)))
            (staff: s, pe: pe),
      ]..sort((x, y) => engravedX(x.staff, x.pe.position.dx)
          .compareTo(engravedX(y.staff, y.pe.position.dx)));
      bool keeps(int i, int j, double need) {
        final a = items[i], b = items[j];
        final engraved = engravedX(b.staff, b.pe.position.dx) -
            engravedX(a.staff, a.pe.position.dx);
        final gap = place(b.staff, b.pe) - place(a.staff, a.pe);
        return gap + 1e-6 >= math.min(engraved, need);
      }

      var afterNote = false;
      for (var i = 0; i < items.length; i++) {
        final element = items[i].pe.element;
        if (_isEvent(element)) afterNote = true;
        if (!afterNote || !_isSign(element)) continue;
        if (!keeps(i - 1, i, _kMinNoteGap * staffSpace)) return false;
        if (i + 1 == items.length) continue;
        final next = items[i + 1].pe.element;
        final reach = engine.elementRightExtent(element) +
            (_isEvent(next) ? engine.elementLeftExtent(next) : 0.0);
        if (!keeps(i, i + 1, reach)) return false;
      }
    }
    return true;
  }

  static bool _isSign(MusicalElement e) =>
      e is Clef || e is KeySignature || e is TimeSignature;

  /// Minimum spacing for [_clears], in staff spaces. Web's `MIN_NOTE_GAP`
  /// (0.354 staff heights), its last-note margin (half a staff height: a
  /// notehead plus stem and flag), and its first-note margin (half a
  /// notehead).
  static const double _kMinNoteGap = 1.4;
  static const double _kBeforeBarline = 2.0;
  static const double _kAfterBarline = 0.6;

  /// Maps a staff's own X onto [grid], piecewise-linearly between that staff's
  /// X at each grid onset ([anchors]).
  double Function(double) _remapper(
    List<({double onset, double x})> anchors,
    ({List<double> onsets, List<double> shared}) grid,
  ) {
    const double leftMargin = 0.0;
    final shared = grid.shared;
    // This staff's own X at each shared onset -> the shared X there.
    final from = [for (final onset in grid.onsets) _xAtOnset(anchors, onset)];
    return (double x) {
      if (x <= from.first) {
        final lo = leftMargin, hi = from.first;
        final sLo = leftMargin, sHi = shared.first;
        if (hi - lo < 1e-6) return sLo;
        return sLo + (x - lo) / (hi - lo) * (sHi - sLo);
      }
      for (var k = 0; k < from.length - 1; k++) {
        if (x <= from[k + 1]) {
          final lo = from[k], hi = from[k + 1];
          final sLo = shared[k], sHi = shared[k + 1];
          if (hi - lo < 1e-6) return sLo;
          return sLo + (x - lo) / (hi - lo) * (sHi - sLo);
        }
      }
      return x + (shared.last - from.last);
    };
  }

  /// Puts every staff of a system on ONE shared horizontal time grid.
  ///
  /// This used to align only the content-start and the BARLINES, remapping the
  /// inside of each measure proportionally to each staff's own spacing. Inside
  /// a bar the staves therefore disagreed: with four quarters in the treble and
  /// two halves in the bass, beat 3 landed 38 px apart (>3 staff spaces) — the
  /// single most damaging engraving defect for keyboard and ensemble music.
  ///
  /// Now the anchors are MUSICAL ONSETS. For every onset present on any staff
  /// the shared X is the widest requirement across staves (so nothing is
  /// squeezed), and each staff is remapped piecewise-linearly onto that grid.
  /// Because the shared X is the max of monotonic functions it is itself
  /// monotonic, so the remap can never reorder a staff's events.
  void _alignStaves(List<_StaffLayout> layouts) {
    if (layouts.isEmpty) return;

    final perStaff = [for (final l in layouts) _onsetAnchorsOf(l.elements)];
    if (perStaff.every((a) => a.isEmpty)) return;

    final grid = _engravedGrid(perStaff);
    if (grid == null) return;

    final remaps = [
      for (final anchors in perStaff)
        anchors.isEmpty ? null : _remapper(anchors, grid),
    ];
    double engravedX(int s, double x) => remaps[s]?.call(x) ?? x;
    double Function(int staff, PositionedElement pe) place =
        (s, pe) => engravedX(s, pe.position.dx);

    if (proportionalSpacing) {
      final timed = [
        for (final l in layouts)
          _onsetAnchorsOf(l.elements, barlinesYieldToNotes: true),
      ];
      final engraved = _engravedGrid(timed);
      final proportional =
          engraved == null ? null : _proportionalGrid(engraved);
      if (proportional != null) {
        final timedPlace =
            _timedPlacement(layouts, timed, proportional, engravedX);
        if (_clears(layouts, timedPlace, engravedX)) place = timedPlace;
      }
    }

    for (var s = 0; s < layouts.length; s++) {
      if (remaps[s] == null) continue;

      final remapped = <PositionedElement>[];
      for (final pe in layouts[s].elements) {
        final nx = place(s, pe);
        remapped.add(pe.movedTo(Offset(nx, pe.position.dy)));
        // Keep the engine's note-X map (used by beams) in sync.
        if (pe.element is Note) {
          layouts[s].engine.overrideNoteX(pe.element as Note, nx);
        } else if (pe.element is Chord) {
          for (final n in (pe.element as Chord).notes) {
            layouts[s].engine.overrideNoteX(n, nx);
          }
        } else if (pe.element is Tuplet) {
          // A tuplet's children sit on their own grid anchored on the tuplet;
          // remapping only the tuplet left them at pre-alignment coordinates,
          // which beams and hit-testing read.
          layouts[s].engine.overrideTupletX(pe.element as Tuplet, nx);
        }
      }
      layouts[s] = _StaffLayout(remapped, layouts[s].engine);
    }
  }

  // --- Painting -------------------------------------------------------------

  @override
  void paint(Canvas canvas, Size size) {
    if (metadata.isNotLoaded || _systems.isEmpty) return;

    // Shift the whole system right to leave room for the brace/bracket, and
    // down by whatever headroom the music above the top staff needs.
    canvas.translate(_bracePad, contentTopInset);

    final baseline0 = _baseline0;
    for (var sysIdx = 0; sysIdx < _systems.length; sysIdx++) {
      final layouts = _systems[sysIdx];
      if (layouts.isEmpty) continue;
      canvas.save();
      canvas.translate(0, sysIdx * systemBlockHeight);
      _paintSystem(canvas, size, layouts, baseline0);
      canvas.restore();
    }
  }

  void _paintSystem(
    Canvas canvas,
    Size size,
    List<_StaffLayout> layouts,
    double baseline0,
  ) {
    // Notes drawn by the cross-staff beam pass (skipped by their home staff).
    final skipPerStaff = [
      for (var i = 0; i < layouts.length; i++)
        _crossStaffNotesOf(layouts, i),
    ];

    for (var i = 0; i < layouts.length; i++) {
      canvas.save();
      canvas.translate(0, i * staffGap);
      final coords = StaffCoordinateSystem(
        staffSpace: staffSpace,
        staffBaseline: Offset(0, baseline0),
      );
      final renderer = StaffRenderer(
        coordinates: coords,
        metadata: metadata,
        theme: theme,
      );
      renderer.renderStaff(
        canvas,
        layouts[i].elements,
        size,
        layoutEngine: layouts[i].engine,
        // Barlines are drawn once across the whole system below, so the staves
        // don't draw their own (which would double up and not connect).
        renderBarlines: false,
        skipNotes: skipPerStaff[i],
        // Bar numbers belong to the SYSTEM, so only the top staff prints them.
        renderMeasureNumbers: i == 0,
      );
      canvas.restore();
    }

    // Cross-staff beam groups, drawn after the staves so the beam sits between.
    _drawCrossStaffBeams(canvas, baseline0, layouts);

    // Vertical extent of the system: top line of the first staff to the bottom
    // line of the last staff (staff lines span 4 staff spaces around baseline).
    final topY = baseline0 - staffSpace * 2;
    final bottomY =
        (layouts.length - 1) * staffGap + baseline0 + staffSpace * 2;

    // Draw every barline once as a continuous line spanning the whole system,
    // so connected staves share unbroken barlines (and the final barline too).
    for (final bl in _systemBarlines(layouts)) {
      _drawSystemBarline(canvas, bl.x, bl.type, topY, bottomY);
    }

    // Each group carries its own brace/bracket, spanning only its own staves.
    final bracket = BracketRenderer(
      coordinates: StaffCoordinateSystem(
        staffSpace: staffSpace,
        staffBaseline: Offset(0, baseline0),
      ),
      theme: theme,
      metadata: metadata,
    );
    // Staff lines are drawn from x = 0 (the coordinate origin), so the
    // brace/bracket caps them there and extends left into the reserved _bracePad
    // margin (the whole system is already translated right by _bracePad).
    const leftX = 0.0;
    var staffIdx = 0;
    for (final g in groups) {
      final gTop = baseline0 + staffIdx * staffGap - staffSpace * 2;
      final gBottom =
          baseline0 + (staffIdx + g.staves.length - 1) * staffGap +
              staffSpace * 2;
      bracket.render(canvas, g, gTop, gBottom, leftX);
      staffIdx += g.staves.length;
    }

    // A system-start barline at the left edge joins every staff of the system
    // (the vertical line the brace/bracket caps) — present on any grand staff
    // or multi-staff system, not just multi-group scores.
    if (_allStaves.length > 1) {
      final paint = Paint()
        ..color = theme.barlineColor
        ..strokeWidth =
            metadata.getEngravingDefault('thinBarlineThickness', 0.16) *
                staffSpace;
      canvas.drawLine(Offset(leftX, topY), Offset(leftX, bottomY), paint);
    }
  }

  /// The system's barlines (x + type), taken from the (aligned) first staff —
  /// all staves share the same measure structure in a group.
  List<({double x, BarlineType type})> _systemBarlines(
    List<_StaffLayout> layouts,
  ) {
    return [
      for (final pe in _paintedBarlines(layouts))
        (x: pe.position.dx, type: (pe.element as Barline).type),
    ];
  }

  /// The barline elements that are painted: the first staff's.
  Iterable<PositionedElement> _paintedBarlines(List<_StaffLayout> layouts) =>
      layouts.isEmpty
          ? const []
          : layouts.first.elements.where((pe) => pe.element is Barline);

  /// The vertical lines of a barline of [type]: each one's offset from the
  /// barline's x, and its thickness.
  List<({double dx, double width})> _barlineLines(BarlineType type) {
    final thin = metadata.getEngravingDefault('thinBarlineThickness', 0.16) *
        staffSpace;
    final thick = metadata.getEngravingDefault('thickBarlineThickness', 0.5) *
        staffSpace;
    return switch (type) {
      BarlineType.final_ || BarlineType.lightHeavy => [
          (dx: 0, width: thin),
          (dx: thin * 0.5 + staffSpace * 0.45 + thick * 0.5, width: thick),
        ],
      BarlineType.heavy => [(dx: 0, width: thick)],
      BarlineType.double || BarlineType.lightLight => [
          (dx: 0, width: thin),
          (dx: staffSpace * 0.45, width: thin),
        ],
      BarlineType.none => const [],
      _ => [(dx: 0, width: thin)],
    };
  }

  /// How far right of its x a barline's ink reaches: the far edge of its
  /// rightmost line.
  double _barlineRightExtent(BarlineType type) {
    final lines = _barlineLines(type);
    return lines.isEmpty ? 0.0 : lines.last.dx + lines.last.width / 2;
  }

  /// Draws a single system-spanning barline of the given [type] from [topY] to
  /// [bottomY]. Normal barlines are one thin line; final/heavy barlines add a
  /// thick line; double/light-light draws two thin lines.
  void _drawSystemBarline(
    Canvas canvas,
    double x,
    BarlineType type,
    double topY,
    double bottomY,
  ) {
    for (final line in _barlineLines(type)) {
      canvas.drawLine(
        Offset(x + line.dx, topY),
        Offset(x + line.dx, bottomY),
        Paint()
          ..color = theme.barlineColor
          ..strokeWidth = line.width
          ..strokeCap = StrokeCap.butt,
      );
    }
  }

  // --- Cross-staff beams ----------------------------------------------------

  /// Notes of staff [home] that belong to a beam group containing a cross-staff
  /// note. The home staff skips drawing them; the cross-staff pass draws them.
  Set<Note> _crossStaffNotesOf(List<_StaffLayout> layouts, int home) {
    final out = <Note>{};
    for (final g in _crossStaffGroups(layouts[home])) {
      out.addAll(g);
    }
    return out;
  }

  /// Beam runs (start..end) among positioned elements that contain a
  /// cross-staff note. Works regardless of whether the beam was rendered via the
  /// advanced or the simple path.
  ///
  /// The run is read through [LayoutEngine.beamOf], never off `Note.beam`
  /// (ADR-005): since 2.7.2 the engine publishes its grouping as a value and
  /// leaves the model alone, so the field is null for every automatically
  /// beamed note and this walk found ZERO runs — measured on four quavers with
  /// the middle two cross-staffed, model `[null, null, null, null]` against
  /// engine `[start, end, start, end]`.
  List<List<Note>> _crossStaffGroups(_StaffLayout layout) {
    final groups = <List<Note>>[];
    List<Note>? cur;
    for (final pe in layout.elements) {
      final e = pe.element;
      if (e is! Note) continue;
      switch (layout.engine.beamOf(e)) {
        case BeamType.start:
          cur = [e];
          break;
        case BeamType.inner:
          cur?.add(e);
          break;
        case BeamType.end:
          if (cur != null) {
            cur.add(e);
            if (cur.any((n) => n.crossStaffMove != 0)) groups.add(cur);
            cur = null;
          }
          break;
        case null:
          cur = null;
          break;
      }
    }
    return groups;
  }

  /// 8va/8vb displacement in force at each note of every staff of the system,
  /// built once on first use.
  ///
  /// The cross-staff beam pass below re-derives a notehead's Y from its pitch,
  /// so it has to apply the SAME bracket displacement `LayoutEngine` and
  /// `StaffRenderer` applied — otherwise a cross-staff note under an 8va would
  /// be drawn an octave away from the very beam it belongs to. The clef comes
  /// from the TARGET staff (that is the staff the notehead is printed on) but
  /// the bracket comes from the note's OWN staff, which is where the bracket is
  /// written.
  Map<Note, int>? _octaveShiftCache;

  int _octaveShiftOf(Note note) {
    final cache = _octaveShiftCache ??= _buildOctaveShifts();
    return cache[note] ?? 0;
  }

  Map<Note, int> _buildOctaveShifts() {
    final shifts = <Note, int>{};
    for (final staff in _allStaves) {
      final span = OctaveSpanTracker();
      for (var i = 0; i < staff.measures.length; i++) {
        for (final element in staff.measures[i].allElements) {
          final shift = span.advance(element, measureIndex: i);
          if (shift == 0) continue;
          if (element is Note) {
            shifts[element] = shift;
          } else if (element is Chord) {
            for (final note in element.notes) {
              shifts[note] = shift;
            }
          }
        }
      }
    }
    return shifts;
  }

  /// Draws beam groups that straddle two staves: each notehead on its target
  /// staff, stems reaching a single beam placed between the staves.
  void _drawCrossStaffBeams(
    Canvas canvas,
    double baseline0,
    List<_StaffLayout> layouts,
  ) {
    final ss = staffSpace;
    final noteheadChar = metadata.getCodepoint('noteheadBlack');
    final noteheadW =
        (metadata.getGlyphAdvanceWidth('noteheadBlack') ?? 1.18) * ss;
    final stemW = metadata.getEngravingDefault('stemThickness', 0.12) * ss;
    final beamThick = metadata.getEngravingDefault('beamThickness', 0.5) * ss;
    final fontSize = ss * 4.0;
    final stemPaint = Paint()
      ..color = theme.stemColor
      ..strokeWidth = stemW;
    final beamPaint = Paint()..color = theme.stemColor;

    for (var home = 0; home < layouts.length; home++) {
      // Note X positions from the (aligned) positioned elements.
      final noteX = <Note, double>{};
      for (final pe in layouts[home].elements) {
        if (pe.element is Note) noteX[pe.element as Note] = pe.position.dx;
      }
      for (final g in _crossStaffGroups(layouts[home])) {
        final pts = <({double x, double y})>[];
        for (final note in g) {
          final x = noteX[note];
          if (x == null) continue;
          final target = (home + note.crossStaffMove)
              .clamp(0, _allStaves.length - 1);
          final pos = StaffPositionCalculator.calculate(
            note.pitch,
            // The clef in force on the DESTINATION staff at this X. It used to
            // be that staff's FIRST clef, so a destination staff that changed
            // clef during the system placed every later cross-staff notehead
            // by its opening clef instead.
            _clefAtX(layouts[target].elements, x),
            extraOctaveShift: _octaveShiftOf(note),
          );
          final y = baseline0 + target * staffGap - pos * ss * 0.5;
          pts.add((x: x, y: y));

          // Notehead glyph (noteheadBlack is ~baseline-centred vertically).
          if (noteheadChar.isNotEmpty) {
            final tp = TextPainter(
              text: TextSpan(
                text: noteheadChar,
                style: TextStyle(
                  // Never name the font literally: the engine is SMuFL-based,
                  // not Bravura-based, and the descriptor is what makes a
                  // different SMuFL font swappable.
                  fontFamily: metadata.font.fontFamily,
                  package: metadata.font.fontPackage,
                  fontSize: fontSize,
                  color: theme.noteheadColor,
                  height: 1.0,
                ),
              ),
              textDirection: TextDirection.ltr,
            )..layout();
            final baselineFromTop =
                tp.computeDistanceToActualBaseline(TextBaseline.alphabetic);
            tp.paint(canvas, Offset(x, y - baselineFromTop));
          }
        }
        if (pts.length < 2) continue;

        var minY = pts.first.y, maxY = pts.first.y;
        for (final p in pts) {
          if (p.y < minY) minY = p.y;
          if (p.y > maxY) maxY = p.y;
        }
        final beamY = (minY + maxY) / 2;

        // Stems attach at the notehead edge nearest the beam: a note below the
        // beam stems up (right edge); a note above stems down (left edge).
        double stemXof(({double x, double y}) p) => p.y > beamY
            ? p.x + noteheadW - stemW * 0.5
            : p.x + stemW * 0.5;
        for (final p in pts) {
          final sx = stemXof(p);
          canvas.drawLine(Offset(sx, p.y), Offset(sx, beamY), stemPaint);
        }
        final xs = pts.map(stemXof).toList()..sort();
        canvas.drawRect(
          Rect.fromLTRB(
            xs.first - stemW * 0.5,
            beamY - beamThick / 2,
            xs.last + stemW * 0.5,
            beamY + beamThick / 2,
          ),
          beamPaint,
        );
      }
    }
  }

  @override
  bool shouldRepaint(covariant GrandStaffPainter oldDelegate) {
    return !identical(oldDelegate.groups, groups) ||
        oldDelegate.staffSpace != staffSpace ||
        oldDelegate.availableWidth != availableWidth ||
        oldDelegate.measuresPerSystem != measuresPerSystem;
  }
}
