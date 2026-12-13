import 'dart:math' as math;
import 'dart:typed_data';

import 'package:vector_math/vector_math_64.dart';

/// coverage — know what's been scanned, and guide the user to the gaps.
///
/// The #1 complaint about a phone scan is "a lot is missing": occluded areas,
/// ceilings, dark corners the beam never reached. The fix is not more cleanup —
/// it's telling the user WHILE they scan where the holes are, so they fill them.
///
/// This is the deterministic coverage model the capture UI drives:
///   • the growing mesh's vertices are dropped into a coarse voxel grid,
///   • each voxel remembers how many verts landed in it (a density = confidence),
///   • from that we derive: total coverage %, and the biggest UNSEEN direction /
///     region so the UI can say "scan the ceiling" or "cover the far-left corner".
///
/// Pure Dart, cheap (incremental voxel inserts), no platform. On-device.
///
/// Absolute coverage guidance (review item I04) reads per-cell EVIDENCE out of
/// the same grid. What the cells can honestly know is bounded by what the
/// native side hands over per frame — depth frames and camera poses never
/// cross the bridge; Dart receives world-space vertex batches, a frame count,
/// a typed tracking state, and (Android only) the fused grid's fill ratio.
/// Consequences, kept explicit:
///   • "two viewing directions" is NOT computable here (no view origins) —
///     the well-observed criterion is re-observation across delivered batches.
///   • "observed at two distances" is NOT computable either (no camera pose).
///   • staleness uses the delivered frame count and tracking state only.
class CoverageGrid {
  CoverageGrid({this.voxel = 0.25});

  /// Voxel edge in metres. 25 cm is a good room-scale coverage cell — fine enough
  /// to spot a missing wall section, coarse enough to stay cheap.
  final double voxel;

  final Map<int, int> _cells = {}; // packed voxel key → vert count (density)

  /// Packed voxel key → number of DELIVERED BATCHES ([addVertices] calls) that
  /// contributed at least one vertex to the cell. The repetition evidence for
  /// "well-observed": a lone spurious vertex lights a cell once; a cell hit
  /// again by a later batch was re-observed at a later time.
  final Map<int, int> _cellPasses = {};

  /// Packed voxel key → frame count of the last batch that touched the cell
  /// (the delivered [CaptureEvent.frameCount]). Null when no batch carried a
  /// frame count — the frame-staleness rule then stays silent for the cell.
  final Map<int, int?> _cellLastFrame = {};

  /// The frame count at which tracking was last reported lost (typed state
  /// `trackingLost` / `limitedTracking`). Cells last seen at or before this
  /// frame are stale by the tracking rule until re-observed. Null while
  /// tracking was never lost.
  int? _trackingLostAtFrame;

  Vector3? _min, _max;

  int get filledCells => _cells.length;

  /// True while no vertex has ever been inserted.
  bool get isEmpty => _cells.isEmpty;

  int _key(double x, double y, double z) {
    final ix = (x / voxel).floor();
    final iy = (y / voxel).floor();
    final iz = (z / voxel).floor();
    return (ix & 0x1FFFFF) | ((iy & 0x1FFFFF) << 21) | ((iz & 0x1FFFFF) << 42);
  }

  static int _ixOf(int key) => (key & 0x1FFFFF).toSigned(21);
  static int _iyOf(int key) => ((key >> 21) & 0x1FFFFF).toSigned(21);
  static int _izOf(int key) => ((key >> 42) & 0x1FFFFF).toSigned(21);

  /// Insert a batch of world-space vertices (the growing mesh). Incremental.
  ///
  /// Each call is one DELIVERED BATCH (one event's geometry). [frameCount] is
  /// the sending event's frame count, for the staleness rule; omit it only in
  /// contexts that have no frame count (tests of the density model).
  void addVertices(Float32List positions, {int? frameCount}) {
    for (var i = 0; i + 2 < positions.length; i += 3) {
      final x = positions[i], y = positions[i + 1], z = positions[i + 2];
      final k = _key(x, y, z);
      _cells.update(k, (c) => c + 1, ifAbsent: () => 1);
      _cellPasses.update(k, (p) => p + 1, ifAbsent: () => 1);
      _cellLastFrame[k] = frameCount;
      _min ??= Vector3(x, y, z);
      _max ??= Vector3(x, y, z);
      _min!..x = math.min(_min!.x, x)..y = math.min(_min!.y, y)..z = math.min(_min!.z, z);
      _max!..x = math.max(_max!.x, x)..y = math.max(_max!.y, y)..z = math.max(_max!.z, z);
    }
  }

  /// Record that tracking was reported lost at [frameCount] (see
  /// [_trackingLostAtFrame]).
  void markTrackingLost(int frameCount) {
    _trackingLostAtFrame = frameCount;
  }

  /// Fraction of the scanned bounding volume's floor-plan cells that have data —
  /// a 0..1 "how complete does this look" estimate (honest: it can't know rooms
  /// you never entered, so it measures completeness of what you've touched).
  double coverage() {
    if (_min == null || _cells.isEmpty) return 0;
    final span = _max! - _min!;
    // expected cells across the scanned footprint (x–z plane), 1 layer deep:
    final nx = math.max(1, (span.x / voxel).ceil());
    final nz = math.max(1, (span.z / voxel).ceil());
    final expected = nx * nz;
    // distinct (ix,iz) columns we actually have data in
    final columns = <int>{};
    for (final k in _cells.keys) {
      final ix = (k & 0x1FFFFF);
      final iz = ((k >> 42) & 0x1FFFFF);
      columns.add((ix & 0x1FFFFF) | (iz << 21));
    }
    return math.min(1.0, columns.length / expected);
  }

  /// The most under-covered direction, as a hint the UI can turn into words.
  /// Returns null when coverage is even / not enough data yet.
  CoverageHint? biggestGap() {
    if (_min == null || _cells.length < 8) return null;
    final ctr = (_min! + _max!) * 0.5;

    // Bucket density into 6 directions from the centre; the emptiest = the gap.
    final dir = <String, int>{'left': 0, 'right': 0, 'up': 0, 'down': 0, 'front': 0, 'back': 0};
    for (final e in _cells.entries) {
      final ix = (e.key & 0x1FFFFF).toSigned(21);
      final iy = ((e.key >> 21) & 0x1FFFFF).toSigned(21);
      final iz = ((e.key >> 42) & 0x1FFFFF).toSigned(21);
      final wx = ix * voxel, wy = iy * voxel, wz = iz * voxel;
      if (wx < ctr.x) dir['left'] = dir['left']! + e.value; else dir['right'] = dir['right']! + e.value;
      if (wy < ctr.y) dir['down'] = dir['down']! + e.value; else dir['up'] = dir['up']! + e.value;
      if (wz < ctr.z) dir['back'] = dir['back']! + e.value; else dir['front'] = dir['front']! + e.value;
    }
    // find the emptiest axis end with a meaningful imbalance. Axes along which
    // the data has (near-)no extent are skipped: a planar scan (a floor, a
    // single wall) otherwise always reports the planar axis as "empty" — the
    // y axis of a floor is fully covered by definition, not a gap.
    final span = _max! - _min!;
    bool alive(String d) => switch (d) {
          'left' || 'right' => span.x >= voxel,
          'down' || 'up' => span.y >= voxel,
          _ => span.z >= voxel,
        };
    final entries = dir.entries.where((e) => alive(e.key)).toList()
      ..sort((a, b) => a.value.compareTo(b.value));
    if (entries.isEmpty) return null;
    final emptiest = entries.first;
    final fullest = entries.last;
    if (fullest.value == 0) return null;
    final ratio = emptiest.value / fullest.value;
    if (ratio > 0.5) return null; // coverage is fairly even — no strong hint
    return CoverageHint(direction: emptiest.key, ratio: ratio);
  }

  void clear() {
    _cells.clear();
    _cellPasses.clear();
    _cellLastFrame.clear();
    _trackingLostAtFrame = null;
    _min = _max = null;
  }

  // ── absolute coverage (I04): three cell states from measured evidence ───────

  /// The three states a stored cell can hold, from measured evidence only.
  /// Mutually exclusive, checked in this order: STALE outranks (it is the
  /// "do not trust what you see here any more" label), then WELL-OBSERVED,
  /// then SEEN.
  ///
  ///   seen          — at least one observation (a vertex landed in it).
  ///   wellObserved  — observed in at least [kWellObservedMinPasses] distinct
  ///                   delivered batches. The repetition evidence the delivered
  ///                   data supports: poses are NOT handed to Dart, so "seen
  ///                   from two viewing directions / two distances" is NOT
  ///                   computable; re-observation by a later batch IS. The
  ///                   threshold 2 is a choice (one pass can be one frame's
  ///                   transient return; two passes cannot).
  ///   stale         — seen, but (a) tracking was reported lost at or after the
  ///                   cell's last observation (the delivered typed state; the
  ///                   pose the cell was observed under may no longer hold), or
  ///                   (b) the cell was not seen again for
  ///                   [kStaleAfterFrames] frames — a CHOICE (~3 s at the
  ///                   ~30 fps the frame counter rises at), not derived data.
  static CoverageCellState stateOf({
    required int passes,
    required int? lastFrame,
    required int? trackingLostAtFrame,
    required int currentFrame,
  }) {
    if (lastFrame != null) {
      final lostSince = trackingLostAtFrame != null && lastFrame <= trackingLostAtFrame;
      final unrefreshed =
          currentFrame - lastFrame >= kStaleAfterFrames;
      if (lostSince || unrefreshed) return CoverageCellState.stale;
    } else if (trackingLostAtFrame != null) {
      // The cell was observed before any frame counts were delivered; a
      // tracking loss after that makes the observation unverifiable in time.
      return CoverageCellState.stale;
    }
    if (passes >= kWellObservedMinPasses) return CoverageCellState.wellObserved;
    return CoverageCellState.seen;
  }

  /// The cell's state right now (see [stateOf]).
  CoverageCellState stateOfKey(int key, {required int currentFrame}) =>
      stateOf(
        passes: _cellPasses[key] ?? 0,
        lastFrame: _cellLastFrame[key],
        trackingLostAtFrame: _trackingLostAtFrame,
        currentFrame: currentFrame,
      );

  /// The absolute-coverage summary for the current frame — the numbers the
  /// capture guidance line and the report print. Null while empty (nothing
  /// measured, nothing claimed).
  CoverageSummary? summary({required int currentFrame}) {
    if (_cells.isEmpty) return null;
    // Stored space: the cells the scan has touched, from the CELL INDEX range
    // (not the metre span — ceil() under-counts a span that ends exactly on a
    // cell boundary). Flat axes are one layer by construction.
    var minIx = 1 << 40, maxIx = -(1 << 40);
    var minIy = 1 << 40, maxIy = -(1 << 40);
    var minIz = 1 << 40, maxIz = -(1 << 40);
    void span(int k) {
      final ix = _ixOf(k), iy = _iyOf(k), iz = _izOf(k);
      minIx = math.min(minIx, ix); maxIx = math.max(maxIx, ix);
      minIy = math.min(minIy, iy); maxIy = math.max(maxIy, iy);
      minIz = math.min(minIz, iz); maxIz = math.max(maxIz, iz);
    }

    for (final k in _cells.keys) {
      span(k);
    }
    final nx = maxIx - minIx + 1, ny = maxIy - minIy + 1, nz = maxIz - minIz + 1;
    final stored = nx * ny * nz;
    var well = 0, stale = 0, floorCells = 0, ceilingCells = 0;
    for (final k in _cells.keys) {
      switch (stateOfKey(k, currentFrame: currentFrame)) {
        case CoverageCellState.stale:
          stale++;
        case CoverageCellState.wellObserved:
          well++;
        case CoverageCellState.seen:
          break;
      }
      final iy = _iyOf(k);
      if (iy == minIy) floorCells++;
      if (iy == maxIy) ceilingCells++;
    }
    // Floor/ceiling goals: the layer's SEEN cells over its EXTENT — the
    // footprint (nx·nz) the layer spans, same cells whether or not any vertex
    // landed in the layer. A flat scan (minIy == maxIy) measures one layer as
    // both floor and ceiling; that is what the data supports.
    final footprint = nx * nz;
    return CoverageSummary(
      storedCells: stored,
      seenCells: _cells.length,
      wellObservedCells: well,
      staleCells: stale,
      floorGoal: floorCells / footprint,
      ceilingGoal: ceilingCells / footprint,
      extentX: nx * voxel,
      extentY: ny * voxel,
      extentZ: nz * voxel,
    );
  }
}

/// How well a stored cell is observed right now (see [CoverageGrid.stateOf]).
enum CoverageCellState { seen, wellObserved, stale }

/// Well-observed needs this many distinct delivered batches (a CHOICE — see
/// [CoverageGrid.stateOf]).
const int kWellObservedMinPasses = 2;

/// A seen cell not observed again for this many frames reads stale (a CHOICE:
/// ≈3 s at the ~30 fps the delivered frame counter rises at).
const int kStaleAfterFrames = 90;

/// The absolute-coverage numbers over the stored cells, at one moment.
/// Shares are 0..1 of the STORED cells (the scanned bounding box's cells) —
/// an honest lower bound: it counts measured surface cells against the whole
/// touched volume, air included, and never claims to know rooms never entered.
class CoverageSummary {
  const CoverageSummary({
    required this.storedCells,
    required this.seenCells,
    required this.wellObservedCells,
    required this.staleCells,
    required this.floorGoal,
    required this.ceilingGoal,
    required this.extentX,
    required this.extentY,
    required this.extentZ,
  });

  /// Cells in the scanned bounding box (the stored space).
  final int storedCells;

  /// Cells with at least one observation — the covered set.
  final int seenCells;
  final int wellObservedCells;
  final int staleCells;

  /// Floor layer seen over its footprint extent (0..1); same for the ceiling
  /// layer. See [CoverageGrid.summary].
  final double floorGoal;
  final double ceilingGoal;

  /// The scanned bounding box's edges, in metres (quantised to the voxel).
  final double extentX;
  final double extentY;
  final double extentZ;

  double get coveredShare => seenCells / storedCells;
  double get wellObservedShare => wellObservedCells / storedCells;
  double get staleShare => staleCells / storedCells;

  /// The largest scanned extent, in metres — what the scene-size warning
  /// compares against the preset's depth range.
  double get maxExtentMeters {
    final m = [extentX, extentY, extentZ]
        .reduce((a, b) => a >= b ? a : b);
    return m;
  }

  /// The shares, rounded for storage under the report JSON's `coverage`
  /// key — exactly the keys [CoverageShares] parses back. Stored values keep
  /// four decimals (percent display needs one).
  Map<String, double> toReportJson() => {
        'covered': _round4(coveredShare),
        'wellObserved': _round4(wellObservedShare),
        'stale': _round4(staleShare),
        'floorGoal': _round4(floorGoal),
        'ceilingGoal': _round4(ceilingGoal),
      };

  static double _round4(double v) => (v * 10000).roundToDouble() / 10000;
}

class CoverageHint {
  CoverageHint({required this.direction, required this.ratio});
  final String direction;
  final double ratio;

  /// A short, human instruction for the capture overlay.
  String get message => switch (direction) {
        'up' => 'Tilt up — the ceiling needs coverage',
        'down' => 'Aim down — scan the floor',
        'left' => 'Pan left — that side is thin',
        'right' => 'Pan right — that side is thin',
        'front' => 'Move forward — the far end is unscanned',
        'back' => 'Turn around — behind you is unscanned',
        _ => 'Keep moving to fill the gaps',
      };
}
