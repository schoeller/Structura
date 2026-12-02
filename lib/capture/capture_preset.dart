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
  const CapturePreset({required this.mode, this.record = false});

  /// Room (wide depth range, coarser voxels), Object (close range, finer) or
  /// Outdoor (large outdoor structures, coarsest voxels, approximate at
  /// distance — see [CaptureMode]).
  final CaptureMode mode;

  /// Opt-in deterministic frame recording (STR1) for replay/diagnostics.
  final bool record;

  /// Honest, capability-free label for the preset itself.
  String get label => captureModeLabel(mode);

  @override
  bool operator ==(Object other) =>
      other is CapturePreset && other.mode == mode && other.record == record;

  @override
  int get hashCode => Object.hash(mode, record);

  @override
  String toString() => 'CapturePreset($label, record: $record)';
}
