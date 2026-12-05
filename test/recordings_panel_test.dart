import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:share_plus/share_plus.dart';
import 'package:structura/capture/capture_channel.dart';
import 'package:structura/ui/recordings_panel.dart';

// byType/widgetWithText use exact runtime types and therefore miss the private
// OutlinedButton subtype returned by OutlinedButton.icon.
Finder outlinedButtonWithText(String label) => find.ancestor(
      of: find.text(label),
      matching: find.byWidgetPredicate(
        (widget) => widget is OutlinedButton,
        description: 'OutlinedButton containing "$label"',
      ),
    );

Future<void> settleUi(WidgetTester tester) => tester.pumpAndSettle();

void main() {
  late Directory docs;

  setUp(() {
    docs = Directory.systemTemp.createTempSync('structura-recordings-panel');
  });

  tearDown(() {
    if (docs.existsSync()) docs.deleteSync(recursive: true);
  });

  File makeRecording(
    String session, {
    String name = 'frames.str1',
    bool complete = true,
    int frames = 3,
  }) {
    final dir = Directory(p.join(docs.path, 'recordings', session))
      ..createSync(recursive: true);
    final file = File(p.join(dir.path, name));
    file.writeAsBytesSync(List<int>.filled(256, 1));
    File(p.join(dir.path, 'frames.str1.meta.json')).writeAsStringSync(
      jsonEncode({'complete': complete, 'frames': frames}),
    );
    return file;
  }

  Future<void> pumpPanel(
    WidgetTester tester, {
    RecordingReplayHandler? replayHandler,
    RecordingShareHandler? shareHandler,
  }) async {
    Future<void>? initialRefresh;
    await tester.runAsync(() async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: RecordingsPanel(
                directoryProvider: () async => docs,
                replayHandler: replayHandler,
                shareHandler: shareHandler,
                refreshObserver: (refresh) => initialRefresh = refresh,
              ),
            ),
          ),
        ),
      );
      final refresh = initialRefresh;
      if (refresh == null) {
        throw StateError('RecordingsPanel did not start its initial refresh');
      }
      // Directory and sidecar I/O uses real asynchronous file-system APIs.
      // Await that exact work in runAsync; fake-clock pumps cannot finish it.
      await refresh;
    });
    await settleUi(tester);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.textContaining('Could not list recordings:'), findsNothing);
  }

  OutlinedButton button(
    WidgetTester tester,
    String label, {
    int at = 0,
  }) {
    return tester
        .widgetList<OutlinedButton>(
          outlinedButtonWithText(label),
        )
        .elementAt(at);
  }

  Future<void> tapButton(
    WidgetTester tester,
    String label, {
    Finder? within,
  }) async {
    var target = outlinedButtonWithText(label);
    if (within != null) {
      target = find.descendant(of: within, matching: target);
    }
    expect(target, findsOneWidget);
    await tester.ensureVisible(target);
    await tester.tap(target);
    await tester.pump();
  }

  Future<void> closeResult(WidgetTester tester) async {
    await tester.tap(find.text('Close'));
    await settleUi(tester);
  }

  Finder card(String session) => find.ancestor(
        of: find.text(session),
        matching: find.byType(Card),
      );

  testWidgets(
      'current and legacy partials use the writer sidecar and cannot strict-replay',
      (tester) async {
    makeRecording(
      'current-partial',
      name: 'frames.str1.partial',
      complete: false,
      frames: 7,
    );
    makeRecording(
      'legacy-partial',
      name: 'frames.str1.str1.partial',
      complete: false,
      frames: 5,
    );
    makeRecording('healthy', frames: 9);
    makeRecording('unhealthy', complete: false, frames: 2);
    var replayCalls = 0;
    await pumpPanel(
      tester,
      replayHandler: (path, overrides, timeout) async {
        replayCalls++;
        return const ReplayOutcome(error: 'must not be called');
      },
    );

    // Both names resolve to frames.str1.meta.json, not *.partial.meta.json.
    expect(find.textContaining('7 frames'), findsOneWidget);
    expect(find.textContaining('5 frames'), findsOneWidget);
    expect(find.text('Replay salvage'), findsNWidgets(2));
    expect(button(tester, 'Replay salvage').onPressed, isNull);
    expect(button(tester, 'Replay salvage', at: 1).onPressed, isNull);
    expect(find.text('Replay unavailable'), findsOneWidget);
    expect(button(tester, 'Replay unavailable').onPressed, isNull);

    // Only the complete recording with healthy metadata gets exact Replay.
    expect(find.text('Replay'), findsOneWidget);
    expect(button(tester, 'Replay').onPressed, isNotNull);
    final compareButtons = tester
        .widgetList<OutlinedButton>(
          outlinedButtonWithText('Replay at 30mm'),
        )
        .toList();
    expect(compareButtons, hasLength(4));
    expect(compareButtons.where((b) => b.onPressed != null), hasLength(1));

    await tapButton(
      tester,
      'Replay salvage',
      within: card('current-partial'),
    );
    expect(replayCalls, 0);
  });

  testWidgets('one replay is in flight and the result displays both recipes',
      (tester) async {
    makeRecording('healthy');
    final pending = Completer<ReplayOutcome>();
    var replayCalls = 0;
    await pumpPanel(
      tester,
      replayHandler: (path, overrides, timeout) {
        replayCalls++;
        expect(timeout, const Duration(seconds: 120));
        return pending.future;
      },
    );

    await tapButton(tester, 'Replay');
    expect(replayCalls, 1);
    expect(button(tester, 'Replay').onPressed, isNull);
    expect(button(tester, 'Replay at 30mm').onPressed, isNull);

    await tapButton(tester, 'Replay at 30mm');
    expect(replayCalls, 1, reason: 'disabled controls cannot start more work');

    pending.complete(replayOutcome());
    await settleUi(tester);
    expect(find.text('Replay result'), findsOneWidget);
    expect(find.textContaining('recordingSettings'), findsOneWidget);
    expect(find.textContaining('appliedSettings'), findsOneWidget);
    expect(find.textContaining('0.005'), findsOneWidget);
    expect(find.textContaining('RAY_BAND'), findsOneWidget);

    await closeResult(tester);
    expect(button(tester, 'Replay').onPressed, isNotNull);
    expect(button(tester, 'Replay at 30mm').onPressed, isNotNull);
  });

  testWidgets('baseline comparison is scoped to recording and exact recipe',
      (tester) async {
    makeRecording('session-a');
    makeRecording('session-b');
    var recordedVoxel = 0.005;
    await pumpPanel(
      tester,
      replayHandler: (path, overrides, timeout) async {
        final recording = <String, Object?>{
          'voxelSize': recordedVoxel,
          'integrationMode': 'RAY_BAND',
        };
        final applied = overrides.isEmpty
            ? recording
            : <String, Object?>{
                ...recording,
                'voxelSize': overrides['voxelSize'],
              };
        return replayOutcome(
          frames: path.contains('session-a') ? 11 : 22,
          recordingSettings: recording,
          appliedSettings: applied,
        );
      },
    );

    await tapButton(tester, 'Replay', within: card('session-a'));
    await settleUi(tester);
    await closeResult(tester);

    await tapButton(tester, 'Replay at 30mm', within: card('session-a'));
    await settleUi(tester);
    expect(find.text('Baseline was:'), findsOneWidget);
    await closeResult(tester);

    await tapButton(tester, 'Replay at 30mm', within: card('session-b'));
    await settleUi(tester);
    expect(find.text('Baseline was:'), findsNothing);
    await closeResult(tester);

    // The baseline's applied recipe no longer equals the variant's immutable
    // recording recipe, so stale baseline text must not be presented.
    recordedVoxel = 0.007;
    await tapButton(tester, 'Replay at 30mm', within: card('session-a'));
    await settleUi(tester);
    expect(find.text('Baseline was:'), findsNothing);
    await closeResult(tester);
  });

  testWidgets('share bundles sidecar and existing raw/report evidence',
      (tester) async {
    final recording = makeRecording('shared');
    final dir = recording.parent;
    final meta = File(p.join(dir.path, 'frames.str1.meta.json'));
    final rawMesh = File(p.join(dir.path, 'raw_mesh.stm1'))
      ..writeAsBytesSync(const [1]);
    final rawCloud = File(p.join(dir.path, 'raw_cloud.stc1'))
      ..writeAsBytesSync(const [2]);
    final reportDir = Directory(p.join(dir.path, 'reports'))..createSync();
    final report = File(p.join(reportDir.path, 'replay.json'))
      ..writeAsStringSync('{"frames":3}');

    List<XFile>? shared;
    String? subject;
    // A regular Completer belongs to the fake-async test zone; completing it
    // would schedule the runAsync waiter back onto fake time and deadlock.
    final shareCalled = Completer<void>.sync();
    await pumpPanel(
      tester,
      shareHandler: (files, value) {
        shared = List<XFile>.of(files);
        subject = value;
        shareCalled.complete();
        return Future<void>.value();
      },
    );

    // Added after listing: these must not become part of the frames bundle.
    File(p.join(dir.path, 'other.str1')).writeAsBytesSync(const [9]);
    File(p.join(dir.path, 'other.str1.meta.json'))
        .writeAsStringSync('{"complete":true}');

    final target = outlinedButtonWithText('Share');
    expect(target, findsOneWidget);
    await tester.runAsync(() async {
      await tester.ensureVisible(target);
      await tester.tap(target);
    });
    await settleUi(tester);

    // Sharing camera images is confirmed at the moment of sharing.
    final confirmShare = find.descendant(
      of: find.byType(AlertDialog),
      matching: find.text('Share'),
    );
    expect(find.text('Share this recording?'), findsOneWidget);
    expect(find.textContaining('camera images and depth frames'), findsOneWidget);
    expect(confirmShare, findsOneWidget);
    expect(shared, isNull, reason: 'nothing is shared before the confirmation');

    await tester.runAsync(() async {
      // Wait for the real recursive directory enumeration, not fake time.
      await tester.tap(confirmShare);
      await shareCalled.future;
    });
    await settleUi(tester);
    expect(find.byType(AlertDialog), findsNothing);
    final paths = shared?.map((file) => file.path).toSet();
    expect(paths, {
      recording.path,
      meta.path,
      rawMesh.path,
      rawCloud.path,
      report.path,
    });
    expect(paths?.first, recording.path);
    expect(subject, 'Structura STR1 recording and diagnostics');
  });

  testWidgets('share is cancelled: nothing leaves the device', (tester) async {
    makeRecording('private');
    var shareCalls = 0;
    await pumpPanel(
      tester,
      shareHandler: (files, value) async => shareCalls++,
    );

    final target = outlinedButtonWithText('Share');
    await tester.runAsync(() async {
      await tester.ensureVisible(target);
      await tester.tap(target);
    });
    await settleUi(tester);
    expect(find.text('Share this recording?'), findsOneWidget);

    await tester.tap(find.text('Cancel'));
    await settleUi(tester);
    expect(find.byType(AlertDialog), findsNothing);
    expect(shareCalls, 0);

    // Share still works afterwards (the guard was released).
    await tester.runAsync(() async {
      await tester.tap(target);
    });
    await settleUi(tester);
    expect(find.text('Share this recording?'), findsOneWidget);
  });
}

ReplayOutcome replayOutcome({
  int frames = 3,
  Map<String, Object?> recordingSettings = const {
    'voxelSize': 0.005,
    'integrationMode': 'RAY_BAND',
  },
  Map<String, Object?>? appliedSettings,
}) {
  return ReplayOutcome(
    report: <String, dynamic>{
      'frames': frames,
      'voxels': 20,
      'vertices': 8,
      'triangles': 12,
      'points': 8,
      'meshSha256': 'abcdef0123456789abcdef',
      'cloudSha256': '1234567890abcdef123456',
      'recordingSettings': recordingSettings,
      'appliedSettings': appliedSettings ?? recordingSettings,
    },
  );
}
