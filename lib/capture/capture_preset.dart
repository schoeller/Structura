import 'capture_channel.dart';

/// What the user deliberately chose BEFORE a capture starts.
///
/// Built by the setup sheet (`CaptureSetupSheet`) from "New Scan" and handed
/// to `CaptureScreen`, so Room/Object is an explicit decision that reaches the
/// native `start` call instead of an implicit default. Plain immutable data:
/// no capture logic lives here.
class CapturePreset {
  const CapturePreset({required this.mode, this.record = false});

  /// Room (wide depth range, coarser voxels) or Object (close range, finer).
  final CaptureMode mode;

  /// Opt-in deterministic frame recording (STR1) for replay/diagnostics.
  final bool record;

  /// Honest, capability-free label for the preset itself.
  String get label => mode == CaptureMode.room ? 'Room' : 'Object';

  @override
  bool operator ==(Object other) =>
      other is CapturePreset && other.mode == mode && other.record == record;

  @override
  int get hashCode => Object.hash(mode, record);

  @override
  String toString() => 'CapturePreset($label, record: $record)';
}
