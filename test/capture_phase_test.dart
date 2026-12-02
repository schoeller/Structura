import 'package:flutter_test/flutter_test.dart';
import 'package:structura/ui/capture_screen.dart';

/// The pure capture-phase transition table (see `CapturePhase` in
/// capture_screen.dart). These tests pin the contract: the session is only
/// ever live through `starting → recording`, pause/resume/finish are gated by
/// the phase they belong to, an empty field rejects finish, and every
/// failure out of a live or transient state lands in `error`.
void main() {
  group('capturePhaseTransition', () {
    test('choose: preparing → choosing (no-preset path only)', () {
      expect(
        capturePhaseTransition(CapturePhase.preparing, CaptureAction.choose),
        CapturePhase.choosing,
      );
    });

    test('choose is a no-op once anything else is going on', () {
      expect(
        capturePhaseTransition(CapturePhase.recording, CaptureAction.choose),
        CapturePhase.recording,
      );
    });

    test('start can be requested from preparing, choosing and error', () {
      expect(
        capturePhaseTransition(
          CapturePhase.preparing,
          CaptureAction.startRequested,
        ),
        CapturePhase.starting,
      );
      expect(
        capturePhaseTransition(
          CapturePhase.choosing,
          CaptureAction.startRequested,
        ),
        CapturePhase.starting,
      );
      // Retry after an error re-enters starting.
      expect(
        capturePhaseTransition(
          CapturePhase.error,
          CaptureAction.startRequested,
        ),
        CapturePhase.starting,
      );
    });

    test('start cannot be re-requested from a live or finishing session', () {
      expect(
        capturePhaseTransition(
          CapturePhase.recording,
          CaptureAction.startRequested,
        ),
        CapturePhase.recording,
      );
      expect(
        capturePhaseTransition(
          CapturePhase.starting,
          CaptureAction.startRequested,
        ),
        CapturePhase.starting,
      );
    });

    test('started: starting → recording', () {
      expect(
        capturePhaseTransition(CapturePhase.starting, CaptureAction.started),
        CapturePhase.recording,
      );
    });

    test('started is a no-op unless starting', () {
      expect(
        capturePhaseTransition(CapturePhase.recording, CaptureAction.started),
        CapturePhase.recording,
      );
    });

    test('pause from recording → paused', () {
      expect(
        capturePhaseTransition(CapturePhase.recording, CaptureAction.pause),
        CapturePhase.paused,
      );
    });

    test('pause is a no-op unless recording', () {
      expect(
        capturePhaseTransition(CapturePhase.paused, CaptureAction.pause),
        CapturePhase.paused,
      );
      expect(
        capturePhaseTransition(CapturePhase.starting, CaptureAction.pause),
        CapturePhase.starting,
      );
    });

    test('resume from paused → recording', () {
      expect(
        capturePhaseTransition(CapturePhase.paused, CaptureAction.resume),
        CapturePhase.recording,
      );
    });

    test('resume is a no-op unless paused', () {
      expect(
        capturePhaseTransition(CapturePhase.recording, CaptureAction.resume),
        CapturePhase.recording,
      );
    });

    test('finish from recording or paused → finishing', () {
      expect(
        capturePhaseTransition(
          CapturePhase.recording,
          CaptureAction.finishRequested,
        ),
        CapturePhase.finishing,
      );
      expect(
        capturePhaseTransition(
          CapturePhase.paused,
          CaptureAction.finishRequested,
        ),
        CapturePhase.finishing,
      );
    });

    test('finish with zero geometry is rejected (phase unchanged)', () {
      expect(
        capturePhaseTransition(
          CapturePhase.recording,
          CaptureAction.finishRequested,
          hasGeometry: false,
        ),
        CapturePhase.recording,
      );
      expect(
        capturePhaseTransition(
          CapturePhase.paused,
          CaptureAction.finishRequested,
          hasGeometry: false,
        ),
        CapturePhase.paused,
      );
    });

    test('a thrown channel call lands in error from any live state', () {
      for (final phase in CapturePhase.values) {
        if (phase == CapturePhase.preparing || phase == CapturePhase.choosing) {
          continue; // nothing to fail out of before a session exists
        }
        expect(
          capturePhaseTransition(phase, CaptureAction.failed),
          CapturePhase.error,
          reason: '$phase + failed must land in error (never stuck)',
        );
      }
    });

    test('error only accepts a fresh start (Retry) — never pause/finish', () {
      expect(
        capturePhaseTransition(CapturePhase.error, CaptureAction.pause),
        CapturePhase.error,
      );
      expect(
        capturePhaseTransition(CapturePhase.error, CaptureAction.finishRequested),
        CapturePhase.error,
      );
      expect(
        capturePhaseTransition(CapturePhase.error, CaptureAction.failed),
        CapturePhase.error,
      );
    });
  });
}
