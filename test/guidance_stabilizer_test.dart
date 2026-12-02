import 'package:flutter_test/flutter_test.dart';
import 'package:structura/ui/capture_screen.dart';

/// The guidance hysteresis helper ([GuidanceStabilizer]): a freshly computed
/// guidance sentence must only REPLACE the displayed one after it arrived
/// identically twice in a row — the pure [coverageGuidance] flips between
/// candidates on consecutive progress events, and raw flipping reads as
/// flicker on the HUD.
void main() {
  group('GuidanceStabilizer', () {
    test('a sentence is adopted only on its second consecutive update', () {
      final s = GuidanceStabilizer();
      expect(s.update('Turn left'), isNull); // first sighting: held back
      expect(s.update('Turn left'), 'Turn left'); // repeated: adopted
    });

    test('an adopted sentence survives a single differing candidate', () {
      final s = GuidanceStabilizer();
      s.update('Turn left');
      s.update('Turn left');
      expect(s.update('Tilt down'), 'Turn left'); // seen once: still the old
      expect(s.update('Tilt down'), 'Tilt down'); // repeated: switches now
    });

    test('a strictly alternating pair never settles on either sentence',
        () {
      final s = GuidanceStabilizer();
      expect(s.update('A'), isNull);
      expect(s.update('B'), isNull);
      expect(s.update('A'), isNull);
      expect(s.update('B'), isNull);
      expect(s.current, isNull); // honest: genuine flicker shows nothing
    });

    test('one null keeps the line, two consecutive nulls clear it', () {
      final s = GuidanceStabilizer();
      s.update('Turn left');
      s.update('Turn left');
      expect(s.update(null), 'Turn left');
      expect(s.update(null), isNull);
    });

    test('returning to the shown sentence cancels a pending switch', () {
      final s = GuidanceStabilizer();
      s.update('Turn left');
      s.update('Turn left');
      expect(s.update('Tilt down'), 'Turn left'); // pending switch
      expect(s.update('Turn left'), 'Turn left'); // back: pending forgotten
      expect(s.update('Turn left'), 'Turn left'); // still stable on A
    });

    test('reset clears everything at a session restart', () {
      final s = GuidanceStabilizer();
      s.update('Turn left');
      s.update('Turn left');
      s.reset();
      expect(s.current, isNull);
      // A fresh session starts from scratch: the next sentence again needs
      // two consecutive updates — the old line cannot leak through.
      expect(s.update('Tilt up'), isNull);
      expect(s.update('Tilt up'), 'Tilt up');
    });
  });
}
