import 'capture_channel.dart';

/// The display label for a capture mode — the one place mode names live, so
/// the setup sheet, the inline chooser and the HUD details panel cannot drift
/// apart ("Room", "Object", "Outdoor").
String captureModeLabel(CaptureMode mode) => switch (mode) {
      CaptureMode.room => 'Room',
      CaptureMode.object => 'Object',
      CaptureMode.outdoor => 'Outdoor',
    };

/// What the user deliberately chose BEFORE a capture starts.
///
/// Built by the setup sheet (`CaptureSetupSheet`) from "New Scan" and handed
/// to `CaptureScreen`, so Room/Object/Outdoor is an explicit decision that
/// reaches the native `start` call instead of an implicit default. Plain
/// immutable data: no capture logic lives here.
class CapturePreset {
  const CapturePreset({
    required this.mode,
    this.record = false,
    this.flatWalls = false,
    this.liveVectorize = false,
    this.distanceWeight = true,
  });

  /// Room (wide depth range, coarser voxels), Object (close range, finer) or
  /// Outdoor (large outdoor structures, coarsest voxels, approximate at
  /// distance — see [CaptureMode]).
  final CaptureMode mode;

  /// Opt-in deterministic frame recording (STR1) for replay/diagnostics.
  final bool record;

  /// Opt-in experimental flatter-walls integration (Room scans on Android
  /// only): the native engine integrates with the VOXEL_CENTER strategy
  /// instead of the default RAY_BAND — straighter walls, slower per frame.
  /// Default OFF, so default captures are unchanged.
  final bool flatWalls;

  /// Opt-in experimental live object fitting (Room scans on Android only,
  /// Phase 2): the native side streams decimated point snapshots ~1 Hz and
  /// the Dart side refits plane objects live, so the HUD can judge whether
  /// more scanning is needed. iOS has no live point stream yet — deferred
  /// (DECISIONS.md D5). Default OFF, so default captures are unchanged.
  final bool liveVectorize;

  /// The Android far-depth distance weight (DECISIONS.md R32): depth beyond
  /// 4 m counts less in the Android fusion, full weight to 4 m, floored at
  /// 0.25 from 6 m. ON is the native default; OFF is what every capture
  /// made before the weight existed did — the exact pre-weight
  /// integration: every pixel counted at full weight. NOT validated on a
  /// device. The screen sends
  /// the choice only when it is OFF (ON sends nothing on the start call),
  /// so a default capture keeps the exact wire format of before.
  final bool distanceWeight;

  /// Honest, capability-free label for the preset itself.
  String get label => captureModeLabel(mode);

  @override
  bool operator ==(Object other) =>
      other is CapturePreset &&
      other.mode == mode &&
      other.record == record &&
      other.flatWalls == flatWalls &&
      other.liveVectorize == liveVectorize &&
      other.distanceWeight == distanceWeight;

  @override
  int get hashCode =>
      Object.hash(mode, record, flatWalls, liveVectorize, distanceWeight);

  @override
  String toString() => 'CapturePreset($label, record: $record)'
      '${flatWalls ? ', flatWalls: true' : ''}'
      '${liveVectorize ? ', liveVectorize: true' : ''}'
      '${distanceWeight ? '' : ', distanceWeight: false'}';
}
