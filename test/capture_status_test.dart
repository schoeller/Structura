import 'package:flutter_test/flutter_test.dart';
import 'package:structura/capture/capture_channel.dart';
import 'package:structura/ui/capture_screen.dart';

/// The pure native-status-line → HUD-chip mapping, plus the guidance and
/// elapsed-format helpers that hang off it. The native strings here are the
/// literal `status(...)` lines from ArDepthRenderer.kt.
void main() {
  group('captureStatusKindFromNative', () {
    test('known native status lines map to their chip states', () {
      expect(
        captureStatusKindFromNative(
          'AR session starting — move the phone to wake tracking…',
        ),
        CaptureStatusKind.starting,
      );
      expect(
        captureStatusKindFromNative('Tracking ✓ — waiting for depth…'),
        CaptureStatusKind.waitingForDepth,
      );
      expect(
        captureStatusKindFromNative(
          'Waiting for motion tracking — point the camera at a surface and '
          'move slowly.',
        ),
        CaptureStatusKind.limitedTracking,
      );
      expect(
        captureStatusKindFromNative('Depth ✓ — scanning…'),
        CaptureStatusKind.recording,
      );
      expect(
        captureStatusKindFromNative(
          'Preview ✓ — bottom-left shows the scan so far; circle the object '
          'to fill all sides.',
        ),
        CaptureStatusKind.recording,
      );
    });

    test('soft drop warnings stay neutral Recording (raw line lives in Details)',
        () {
      expect(
        captureStatusKindFromNative(
          'Worker behind — frame dropped (scan stays consistent).',
        ),
        CaptureStatusKind.recording,
      );
      expect(
        captureStatusKindFromNative(
          'Buffer pool exhausted — frame dropped before copy.',
        ),
        CaptureStatusKind.recording,
      );
    });

    test('native failures map to Error', () {
      expect(
        captureStatusKindFromNative(
          'Camera unavailable — check permissions, then reopen the scan.',
        ),
        CaptureStatusKind.error,
      );
      expect(
        captureStatusKindFromNative('AR update failed: something broke'),
        CaptureStatusKind.error,
      );
      expect(
        captureStatusKindFromNative('AR session failed: something broke'),
        CaptureStatusKind.error,
      );
    });

    test('matching is case-insensitive', () {
      expect(
        captureStatusKindFromNative('DEPTH ✓ — SCANNING…'),
        CaptureStatusKind.recording,
      );
      expect(
        captureStatusKindFromNative('TRACKING ✓ — WAITING FOR DEPTH…'),
        CaptureStatusKind.waitingForDepth,
      );
      expect(
        captureStatusKindFromNative('AR SESSION STARTING — move the phone'),
        CaptureStatusKind.starting,
      );
      expect(
        captureStatusKindFromNative('CAMERA UNAVAILABLE — check permissions'),
        CaptureStatusKind.error,
      );
    });

    test('unknown and missing strings fall back to neutral Recording', () {
      expect(
        captureStatusKindFromNative('a status line from a newer native build'),
        CaptureStatusKind.recording,
      );
      expect(captureStatusKindFromNative(null), CaptureStatusKind.recording);
      expect(captureStatusKindFromNative(''), CaptureStatusKind.recording);
    });
  });

  group('captureStatusKind', () {
    test('UI phases win over whatever the native line last said', () {
      expect(
        captureStatusKind('Depth ✓ — scanning…', phase: CapturePhase.paused),
        CaptureStatusKind.paused,
      );
      expect(
        captureStatusKind(null, phase: CapturePhase.finishing),
        CaptureStatusKind.finishing,
      );
      expect(
        captureStatusKind(
          'AR session starting — move the phone…',
          phase: CapturePhase.error,
        ),
        CaptureStatusKind.error,
      );
      expect(
        captureStatusKind(null, phase: CapturePhase.starting),
        CaptureStatusKind.starting,
      );
    });

    test('recording defers to the native line', () {
      expect(
        captureStatusKind(
          'Tracking ✓ — waiting for depth…',
          phase: CapturePhase.recording,
        ),
        CaptureStatusKind.waitingForDepth,
      );
      expect(
        captureStatusKind(null, phase: CapturePhase.recording),
        CaptureStatusKind.recording,
      );
    });

    test('a typed state beats the string when the two disagree', () {
      // An old "Depth ✓" string left over from before tracking dropped: the
      // typed field is authoritative, the string is a last-resort fallback.
      expect(
        captureStatusKind(
          'Depth ✓ — scanning…',
          state: 'trackingLost',
          phase: CapturePhase.recording,
        ),
        CaptureStatusKind.trackingLost,
      );
      expect(
        captureStatusKind(
          'Tracking ✓ — waiting for depth…',
          state: 'recording',
          phase: CapturePhase.recording,
        ),
        CaptureStatusKind.recording,
      );
      expect(
        captureStatusKind(
          'AR session starting — move the phone…',
          state: 'error',
          phase: CapturePhase.recording,
        ),
        CaptureStatusKind.error,
      );
    });

    test('busy and unparsable typed states fall back to the string mapping', () {
      expect(
        captureStatusKind(
          'Depth ✓ — scanning…',
          state: 'busy',
          phase: CapturePhase.recording,
        ),
        CaptureStatusKind.recording,
      );
      expect(
        captureStatusKind(
          'Worker behind — frame dropped (scan stays consistent).',
          state: 'busy',
          phase: CapturePhase.recording,
        ),
        CaptureStatusKind.recording,
      );
      expect(
        captureStatusKind(
          'Depth ✓ — scanning…',
          state: 'a-state-from-a-newer-native-build',
          phase: CapturePhase.recording,
        ),
        CaptureStatusKind.recording,
      );
    });

    test('explicit null typed state keeps the string fallback working', () {
      expect(
        captureStatusKind(
          'Tracking ✓ — waiting for depth…',
          state: null,
          phase: CapturePhase.recording,
        ),
        CaptureStatusKind.waitingForDepth,
      );
    });
  });

  group('captureStatusKindFromState', () {
    test('every typed native state maps to its chip state', () {
      expect(
        captureStatusKindFromState('starting'),
        CaptureStatusKind.starting,
      );
      expect(
        captureStatusKindFromState('recording'),
        CaptureStatusKind.recording,
      );
      expect(
        captureStatusKindFromState('waitingForDepth'),
        CaptureStatusKind.waitingForDepth,
      );
      expect(
        captureStatusKindFromState('trackingLost'),
        CaptureStatusKind.trackingLost,
      );
      // iOS ARKit's LIMITED tracking state — Android never reports it; same
      // chip as trackingLost.
      expect(
        captureStatusKindFromState('limitedTracking'),
        CaptureStatusKind.limitedTracking,
      );
      expect(
        captureStatusKindFromState('paused'),
        CaptureStatusKind.paused,
      );
      expect(captureStatusKindFromState('error'), CaptureStatusKind.error);
    });

    test('busy, null, and unknown names yield null (string mapping decides)',
        () {
      expect(captureStatusKindFromState('busy'), isNull);
      expect(captureStatusKindFromState(null), isNull);
      expect(captureStatusKindFromState(''), isNull);
      expect(captureStatusKindFromState('Pending'), isNull);
      expect(captureStatusKindFromState('STARTING'), isNull); // exact names only
    });

    test('trackingLost renders exactly like the legacy limitedTracking chip',
        () {
      // Same condition, two sources: the typed field and the old string.
      expect(
        captureGuidance(CaptureStatusKind.trackingLost),
        captureGuidance(CaptureStatusKind.limitedTracking),
      );
    });
  });

  group('CaptureEvent.fromMap state field', () {
    test('parses the typed state alongside the string', () {
      final e = CaptureEvent.fromMap({
        'coverage': 0.5,
        'status': 'Depth ✓ — scanning…',
        'state': 'recording',
      });
      expect(e.status, 'Depth ✓ — scanning…');
      expect(e.state, 'recording');
    });

    test('absent typed state parses as null (older native builds / iOS)', () {
      final e = CaptureEvent.fromMap({'coverage': 0.5});
      expect(e.state, isNull);
      expect(e.status, isNull);
    });

    test('voxel-grid keys parse when present and stay null when absent', () {
      final full = CaptureEvent.fromMap({
        'coverage': 0.5,
        'voxelFill': 0.83,
        'voxelCapReached': true,
      });
      expect(full.voxelFill, closeTo(0.83, 1e-9));
      expect(full.voxelCapReached, isTrue);

      // Absent keys (iOS / older builds) → null: the HUD stays quiet.
      final bare = CaptureEvent.fromMap({'coverage': 0.5});
      expect(bare.voxelFill, isNull);
      expect(bare.voxelCapReached, isNull);
    });
  });

  group('captureGuidance', () {
    test('one actionable line while scanning, silence otherwise', () {
      expect(captureGuidance(CaptureStatusKind.starting), isNotNull);
      expect(captureGuidance(CaptureStatusKind.recording), isNotNull);
      expect(captureGuidance(CaptureStatusKind.waitingForDepth), isNotNull);
      expect(captureGuidance(CaptureStatusKind.limitedTracking), isNotNull);
      expect(captureGuidance(CaptureStatusKind.trackingLost), isNotNull);
      expect(captureGuidance(CaptureStatusKind.paused), isNull);
      expect(captureGuidance(CaptureStatusKind.finishing), isNull);
      expect(captureGuidance(CaptureStatusKind.error), isNull);
    });

    test('scanning guidance prefers "move slowly sideways" over directions',
        () {
      final recording = captureGuidance(CaptureStatusKind.recording)!;
      expect(recording.toLowerCase(), contains('slowly'));
      expect(recording.toLowerCase(), isNot(contains('pan left')));
      expect(recording.toLowerCase(), isNot(contains('turn around')));
    });
  });

  group('formatCaptureElapsed', () {
    test('formats m:ss, zero-padded seconds', () {
      expect(formatCaptureElapsed(Duration.zero), '0:00');
      expect(formatCaptureElapsed(const Duration(seconds: 5)), '0:05');
      expect(
        formatCaptureElapsed(const Duration(minutes: 1, seconds: 23)),
        '1:23',
      );
      expect(
        formatCaptureElapsed(
          const Duration(hours: 1, minutes: 2, seconds: 3),
        ),
        '62:03',
      );
    });
  });
}
