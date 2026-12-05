import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../capture/capture_channel.dart';
import 'theme.dart';

typedef RecordingDirectoryProvider = Future<Directory> Function();
typedef RecordingReplayHandler = Future<ReplayOutcome> Function(
  String path,
  Map<String, Object?> overrides,
  Duration timeout,
);
typedef RecordingShareHandler = Future<void> Function(
  List<XFile> files,
  String subject,
);

/// Recording management + replay diagnostics: list the opt-in STR1
/// recordings (complete vs salvage-partial, with the meta sidecar's health),
/// replay a selected recording — optionally BASELINE vs ONE changed setting —
/// and share/delete. Privacy is stated in place: a recording persistently
/// stores full-colour camera frames, depth, poses, and session metadata, and
/// sharing it asks for confirmation first.
class RecordingsPanel extends StatefulWidget {
  const RecordingsPanel({
    super.key,
    this.directoryProvider,
    this.replayHandler,
    this.shareHandler,
    this.refreshObserver,
  });

  // Device-free test seams; production uses the real path/channel/share APIs.
  final RecordingDirectoryProvider? directoryProvider;
  final RecordingReplayHandler? replayHandler;
  final RecordingShareHandler? shareHandler;
  final ValueChanged<Future<void>>? refreshObserver;

  @override
  State<RecordingsPanel> createState() => _RecordingsPanelState();
}

class _RecordingEntry {
  _RecordingEntry({required this.file, required this.partial});

  final File file;
  final bool partial; // Current or legacy .str1.partial salvage artifact.

  /// The finalized path, also used by the writer for its `.meta.json` sidecar.
  String get canonicalPath => _canonicalRecordingPath(file.path);
  File get metaFile => File('$canonicalPath.meta.json');
  bool get healthy => !partial && metaComplete;

  int bytes = 0;
  int frames = 0;
  bool metaComplete = false;
}

typedef _BaselineKey = ({String recordingPath, String appliedRecipe});

/// Success hue readable on both themes: the vivid green the dark look was
/// designed with on dark surfaces, and a darkened same-hue shade (≈4:1 on
/// light surfaces) for daylight. Warnings and errors use the theme's
/// [ColorScheme.secondary] / [ColorScheme.error], which each theme already
/// picks for contrast on its own surfaces.
Color _successColor(BuildContext context) =>
    Theme.of(context).brightness == Brightness.light
        ? const Color(0xFF1E8A5A)
        : const Color(0xFF33CC88);

class _RecordingsPanelState extends State<RecordingsPanel> {
  List<_RecordingEntry>? _entries;
  String? _error;
  bool _replayInFlight = false;

  // A variant looks up the baseline whose exact applied recipe is the
  // variant's immutable recording recipe. No cross-recording/global baseline.
  final Map<_BaselineKey, String> _baselineReports = {};

  @override
  void initState() {
    super.initState();
    final refresh = _refresh();
    widget.refreshObserver?.call(refresh);
  }

  Future<void> _refresh() async {
    try {
      final docs = await (widget.directoryProvider ??
          getApplicationDocumentsDirectory)();
      final recRoot = Directory(p.join(docs.path, 'recordings'));
      final entries = <_RecordingEntry>[];
      if (await recRoot.exists()) {
        await for (final f
            in recRoot.list(recursive: true, followLinks: false)) {
          if (f is! File) continue;
          final name = p.basename(f.path);
          final isPartial = name.endsWith(RecordingFormat.partialName);
          if (!name.endsWith(RecordingFormat.fileExtension) && !isPartial) {
            continue;
          }
          final e = _RecordingEntry(file: f, partial: isPartial);
          try {
            e.bytes = await f.length();
            if (await e.metaFile.exists()) {
              final j = jsonDecode(await e.metaFile.readAsString())
                  as Map<String, dynamic>;
              e.frames = (j['frames'] as num?)?.toInt() ?? 0;
              e.metaComplete = j['complete'] as bool? ?? false;
            }
          } catch (_) {
            // Keep the entry with honest incomplete/unknown health defaults.
          }
          entries.add(e);
        }
      }
      entries.sort((a, b) => b.file.path.compareTo(a.file.path));
      if (mounted) {
        setState(() {
          _entries = entries;
          _error = null;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = '$e';
          _entries = [];
        });
      }
    }
  }

  Future<ReplayOutcome> _replay(
    String path, {
    Map<String, Object?> overrides = const {},
  }) {
    const timeout = Duration(seconds: 120);
    final handler = widget.replayHandler;
    if (handler != null) return handler(path, overrides, timeout);
    return CaptureChannel.instance.replayRecording(
      path,
      overrides: overrides,
      timeout: timeout,
    );
  }

  String _summarize(ReplayOutcome o) {
    if (!o.ran) return o.error ?? 'replay failed';
    final r = o.report;
    if (r == null) return 'Replay returned no diagnostic report.';
    String f(String key) => (r[key] as num?)?.toString() ?? '0';
    final s = StringBuffer()
      ..write('frames ${f('frames')} · voxels ${f('voxels')} · '
          '${f('vertices')} verts / ${f('triangles')} tris / ${f('points')} pts');
    final mesh = r['meshSha256'];
    final cloud = r['cloudSha256'];
    if (mesh is String || cloud is String) {
      s.write('\n');
      if (mesh is String) s.write('mesh ${_shortHash(mesh)}');
      if (mesh is String && cloud is String) s.write(' · ');
      if (cloud is String) s.write('cloud ${_shortHash(cloud)}');
    }
    if (r['failureCode'] is String) s.write('\noutcome: ${r['failureCode']}');
    return s.toString();
  }

  @override
  Widget build(BuildContext context) {
    final entries = _entries;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Text(
          'Frame recordings',
          style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: Insets.xs),
        Text(
          'PRIVACY: an opt-in recording persistently stores full-colour camera '
          'frames, depth, confidence, device poses, and session metadata in '
          'this app\'s private storage. It never leaves the device unless you '
          'share it. Deleting a scan deletes its linked recording.',
          style: TextStyle(
            color: Theme.of(context).colorScheme.onSurfaceVariant,
            fontSize: 12,
          ),
        ),
        const SizedBox(height: Insets.m),
        if (_error != null)
          Text(
            'Could not list recordings: $_error',
            style: TextStyle(
              color: Theme.of(context).colorScheme.error,
              fontSize: 13,
            ),
          )
        else if (entries == null)
          const Center(child: CircularProgressIndicator())
        else if (entries.isEmpty)
          Text(
            'No recordings yet — enable "Record frames" on the '
            'capture start panel.',
            style: TextStyle(
              color: Theme.of(context).colorScheme.onSurfaceVariant,
              fontSize: 13,
            ),
          )
        else
          for (final e in entries) _recordingCard(e),
      ],
    );
  }

  Widget _recordingCard(_RecordingEntry e) {
    final canReplay = e.healthy && !_replayInFlight;
    return Card(
      margin: const EdgeInsets.symmetric(vertical: 4),
      child: Padding(
        padding: const EdgeInsets.all(Insets.m),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                  e.healthy
                      ? Icons.videocam_outlined
                      : Icons.warning_amber_outlined,
                  size: 18,
                  color: e.healthy
                      ? _successColor(context)
                      : Theme.of(context).colorScheme.secondary,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    p.basename(e.file.parent.path),
                    style: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                Text(
                  '${(e.bytes / (1024 * 1024)).toStringAsFixed(1)} MB · '
                  '${e.frames} frames${e.healthy ? '' : ' · INCOMPLETE'}',
                  style: TextStyle(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                    fontSize: 12,
                  ),
                ),
              ],
            ),
            const SizedBox(height: Insets.s),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                if (e.partial)
                  OutlinedButton.icon(
                    icon: const Icon(Icons.play_arrow, size: 18),
                    label: const Text('Replay salvage'),
                    onPressed: null,
                  )
                else if (e.metaComplete)
                  OutlinedButton.icon(
                    icon: const Icon(Icons.play_arrow, size: 18),
                    label: const Text('Replay'),
                    onPressed:
                        canReplay ? () => _replayAndShow(e, const {}) : null,
                  )
                else
                  OutlinedButton.icon(
                    icon: const Icon(Icons.play_arrow, size: 18),
                    label: const Text('Replay unavailable'),
                    onPressed: null,
                  ),
                OutlinedButton.icon(
                  icon: const Icon(Icons.compare_arrows, size: 18),
                  label: const Text('Replay at 30mm'),
                  onPressed: canReplay
                      ? () => _replayAndShow(e, const {'voxelSize': 0.03})
                      : null,
                ),
                OutlinedButton.icon(
                  icon: const Icon(Icons.ios_share, size: 18),
                  label: const Text('Share'),
                  onPressed: () => _share(e),
                ),
                OutlinedButton.icon(
                  icon: const Icon(Icons.delete_outline, size: 18),
                  label: const Text('Delete'),
                  onPressed: () => _confirmDelete(e),
                ),
              ],
            ),
            if (!e.healthy) ...[
              const SizedBox(height: Insets.s),
              Text(
                e.partial
                    ? 'Replay salvage unavailable: the current replay API only '
                        'opens recordings in strict mode and exposes no '
                        'incomplete-recovery option.'
                    : 'Exact replay unavailable: the .meta.json sidecar is '
                        'missing, unreadable, or does not mark this recording '
                        'complete.',
                style: TextStyle(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                  fontSize: 12,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Future<void> _replayAndShow(
    _RecordingEntry e,
    Map<String, Object?> overrides,
  ) async {
    if (_replayInFlight || !e.healthy) return;
    final messenger = ScaffoldMessenger.of(context);
    setState(() => _replayInFlight = true);
    messenger.showSnackBar(const SnackBar(content: Text('Replaying…')));
    try {
      final outcome = await _replay(e.file.path, overrides: overrides);
      if (!mounted) return;
      final isBaseline = overrides.isEmpty;
      final label = isBaseline
          ? 'BASELINE'
          : 'VARIANT ${overrides.entries.map((k) => '${k.key}=${k.value}').join(', ')}';
      final displayPath = p.join(
        p.basename(e.file.parent.path),
        p.basename(e.file.path),
      );
      final text = '$displayPath\n$label\n${_summarize(outcome)}\n'
          'recordingSettings (recorded provenance):\n'
          '${_prettySettings(outcome.report?['recordingSettings'])}\n'
          'appliedSettings (this replay):\n'
          '${_prettySettings(outcome.report?['appliedSettings'])}';

      final recordedRecipe = outcome.report?['recordingSettings'];
      final previous = !isBaseline && outcome.ran && recordedRecipe != null
          ? _baselineReports[(
              recordingPath: e.canonicalPath,
              appliedRecipe: _recipeKey(recordedRecipe),
            )]
          : null;
      final appliedRecipe = outcome.report?['appliedSettings'];
      if (isBaseline && outcome.ran && appliedRecipe != null) {
        _baselineReports[(
          recordingPath: e.canonicalPath,
          appliedRecipe: _recipeKey(appliedRecipe),
        )] = text;
      }

      showDialog<void>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Replay result'),
          content: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(text, style: const TextStyle(fontSize: 13)),
                if (previous != null) ...[
                  const SizedBox(height: Insets.m),
                  Text(
                    'Baseline was:',
                    style: TextStyle(
                      fontSize: 12,
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                  ),
                  Text(
                    previous,
                    style: TextStyle(
                      fontSize: 12,
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('Close'),
            ),
          ],
        ),
      );
    } on CaptureFailure catch (f) {
      if (mounted) {
        messenger.showSnackBar(
          SnackBar(content: Text('Replay failed: ${f.explanation}')),
        );
      }
    } catch (err) {
      if (mounted) {
        messenger.showSnackBar(
          SnackBar(content: Text('Replay failed: $err')),
        );
      }
    } finally {
      // This only ends the Dart wait. A timeout does not cancel native replay.
      if (mounted) setState(() => _replayInFlight = false);
    }
  }

  /// True while the share confirmation is up: two taps on Share in the same
  /// frame must open one dialog and start one share.
  bool _shareDialogOpen = false;

  Future<void> _share(_RecordingEntry e) async {
    // The recording leaves the device only after an explicit OK: it holds
    // the camera images of everything the camera saw during that scan, so
    // the user confirms at the moment of sharing, not just at recording.
    if (_shareDialogOpen) return;
    _shareDialogOpen = true;
    bool? confirmed;
    try {
      confirmed = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('Share this recording?'),
          content: const Text(
            'The recording contains the camera images and depth frames of '
            'that scan, along with its session metadata. Anyone you share it '
            'with can view the camera images.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('Cancel'),
            ),
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('Share'),
            ),
          ],
        ),
      );
    } finally {
      _shareDialogOpen = false;
    }
    if (confirmed != true || !mounted) return;
    const subject = 'Structura STR1 recording and diagnostics';
    try {
      final extras = <File>[];
      final seen = <String>{e.file.path};
      if (await e.metaFile.exists() && seen.add(e.metaFile.path)) {
        extras.add(e.metaFile);
      }

      // A recording lives in a dedicated session directory. Include its raw
      // artifacts and reports, recursively when present, but never accidentally
      // bundle a second STR1/partial recording.
      await for (final entity
          in e.file.parent.list(recursive: true, followLinks: false)) {
        if (entity is! File || !seen.add(entity.path)) continue;
        final name = p.basename(entity.path);
        if (_isRecordingName(name) || _isRecordingSidecar(entity.path)) {
          continue;
        }
        extras.add(entity);
      }
      extras.sort((a, b) => a.path.compareTo(b.path));
      if (!mounted) return;
      final files = [XFile(e.file.path), for (final f in extras) XFile(f.path)];
      final handler = widget.shareHandler;
      if (handler != null) {
        await handler(files, subject);
      } else {
        await Share.shareXFiles(files, subject: subject);
      }
    } catch (err) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Share failed: $err')),
        );
      }
    }
  }

  Future<void> _confirmDelete(_RecordingEntry e) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Delete recording?'),
        content: Text(
          'This permanently removes ${e.frames} recorded frames '
          '(${(e.bytes / (1024 * 1024)).toStringAsFixed(1)} MB of full-colour '
          'frames, depth and poses). This cannot be undone.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Keep'),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (ok == true) {
      try {
        await File(e.file.path).parent.delete(recursive: true);
        _baselineReports.removeWhere(
          (key, _) => key.recordingPath == e.canonicalPath,
        );
        if (mounted) _refresh();
      } catch (err) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('Delete failed: $err')),
          );
        }
      }
    }
  }
}

String _canonicalRecordingPath(String path) {
  const legacySuffix = '.str1.str1.partial';
  if (path.endsWith(legacySuffix)) {
    // Old writer: finalPath + '.str1.partial'; meta used finalPath directly.
    return path.substring(0, path.length - RecordingFormat.partialName.length);
  }
  if (path.endsWith(RecordingFormat.partialName)) {
    // Current writer: finalPath + '.partial'; meta still uses finalPath.
    return path.substring(0, path.length - '.partial'.length);
  }
  return path;
}

bool _isRecordingName(String name) =>
    name.endsWith(RecordingFormat.fileExtension) ||
    name.endsWith(RecordingFormat.partialName);

bool _isRecordingSidecar(String path) {
  const suffix = '.meta.json';
  if (!path.endsWith(suffix)) return false;
  final recordingPath = path.substring(0, path.length - suffix.length);
  return _isRecordingName(p.basename(recordingPath));
}

String _shortHash(String value) =>
    value.length <= 12 ? value : '${value.substring(0, 12)}…';

String _prettySettings(Object? settings) {
  if (settings == null) return 'not reported';
  try {
    return const JsonEncoder.withIndent('  ').convert(settings);
  } catch (_) {
    return '$settings';
  }
}

/// Stable JSON for recipe identity: map insertion order is not a setting.
String _recipeKey(Object? value) => jsonEncode(_sortedJson(value));

Object? _sortedJson(Object? value) {
  if (value is Map) {
    final entries = value.entries
        .map((entry) => MapEntry(entry.key.toString(), entry.value))
        .toList()
      ..sort((a, b) => a.key.compareTo(b.key));
    return <String, Object?>{
      for (final entry in entries) entry.key: _sortedJson(entry.value),
    };
  }
  if (value is List) return value.map(_sortedJson).toList();
  return value;
}
