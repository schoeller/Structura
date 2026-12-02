import 'package:flutter_test/flutter_test.dart';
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
  });

  group('captureGuidance', () {
    test('one actionable line while scanning, silence otherwise', () {
      expect(captureGuidance(CaptureStatusKind.starting), isNotNull);
      expect(captureGuidance(CaptureStatusKind.recording), isNotNull);
      expect(captureGuidance(CaptureStatusKind.waitingForDepth), isNotNull);
      expect(captureGuidance(CaptureStatusKind.limitedTracking), isNotNull);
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
