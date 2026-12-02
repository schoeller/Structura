import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../capture/capture_channel.dart';
import 'theme.dart';

/// Recording management + replay diagnostics: list the opt-in STR1
/// recordings (complete vs salvage-partial, with the meta sidecar's health),
/// replay a selected recording — optionally BASELINE vs ONE changed setting —
/// and share/delete. Privacy is stated in place: a recording persistently
/// stores full-colour camera frames, depth, poses, and session metadata.
class RecordingsPanel extends StatefulWidget {
  const RecordingsPanel({super.key});

  @override
  State<RecordingsPanel> createState() => _RecordingsPanelState();
}

class _RecordingEntry {
  _RecordingEntry({
    required this.file,
    required this.metaFile,
    required this.partial,
  });
  final File file;
  final File metaFile;
  final bool partial; // .str1.partial salvage vs complete .str1

  String get dir => File(file.path).parent.path;
  int bytes = 0;
  int frames = 0;
  bool metaComplete = false;
}


class _RecordingsPanelState extends State<RecordingsPanel> {
  List<_RecordingEntry>? _entries;
  String? _error;

  // baseline vs variant state
  String? _lastBaselineReport;

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  Future<void> _refresh() async {
    try {
      final docs = await getApplicationDocumentsDirectory();
      final recRoot = Directory(p.join(docs.path, 'recordings'));
      final entries = <_RecordingEntry>[];
      if (await recRoot.exists()) {
        await for (final dir in recRoot.list(recursive: true)) {
          if (dir is! Directory) continue;
          for (final f in await dir.list().toList()) {
            if (f is! File) continue;
            final name = p.basename(f.path);
            final isPartial = name.endsWith(RecordingFormat.partialName);
            if (!name.endsWith('.str1') && !isPartial) continue;
            final e = _RecordingEntry(
              file: f,
              metaFile: File(p.join(dir.path, '$name.meta.json')),
              partial: isPartial,
            );
            try {
              e.bytes = await f.length();
              if (await e.metaFile.exists()) {
                final j = jsonDecode(await e.metaFile.readAsString())
                    as Map<String, dynamic>;
                e.frames = (j['frames'] as num?)?.toInt() ?? 0;
                e.metaComplete = j['complete'] as bool? ?? false;
              }
            } catch (_) {/* keep entry with defaults */}
            entries.add(e);
          }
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
    return CaptureChannel.instance.replayRecording(
      path,
      overrides: overrides,
      timeout: const Duration(seconds: 120),
    );
  }

  String _summarize(ReplayOutcome o) {
    if (!o.ran) return o.error ?? 'replay failed';
    final r = o.report!;
    String f(String key) => (r[key] as num?)?.toString() ?? '0';
    final s = StringBuffer()
      ..write('frames ${f('frames')} · voxels ${f('voxels')} · '
          '${f('vertices')} verts / ${f('triangles')} tris / ${f('points')} pts');
    if (r['meshSha256'] is String) {
      s.write('\nmesh ${(r['meshSha256'] as String).substring(0, 12)}… · '
          'cloud ${(r['cloudSha256'] as String).substring(0, 12)}…');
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
        const Text(
          'PRIVACY: an opt-in recording persistently stores full-colour camera '
          'frames, depth, confidence, device poses, and session metadata in '
          'this app\'s private storage. It never leaves the device unless you '
          'share it. Deleting a scan deletes its linked recording.',
          style: TextStyle(color: Colors.white38, fontSize: 12),
        ),
        const SizedBox(height: Insets.m),
        if (_error != null)
          Text(
            'Could not list recordings: $_error',
            style: const TextStyle(color: Color(0xFFFF6B6B), fontSize: 13),
          )
        else if (entries == null)
          const Center(child: CircularProgressIndicator())
        else if (entries.isEmpty)
          const Text(
            'No recordings yet — enable "Record frames" on the '
            'capture start panel.',
            style: TextStyle(color: Colors.white38, fontSize: 13),
          )
        else
          for (final e in entries)
            Card(
              margin: const EdgeInsets.symmetric(vertical: 4),
              child: Padding(
                padding: const EdgeInsets.all(Insets.m),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Icon(
                          e.partial || !e.metaComplete
                              ? Icons.warning_amber_outlined
                              : Icons.videocam_outlined,
                          size: 18,
                          color: e.partial || !e.metaComplete
                              ? const Color(0xFFFFB454)
                              : const Color(0xFF33CC88),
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
                          '${e.frames} frames'
                          '${e.partial || !e.metaComplete ? ' · INCOMPLETE' : ''}',
                          style: const TextStyle(
                            color: Colors.white54,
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
                        OutlinedButton.icon(
                          icon: const Icon(Icons.play_arrow, size: 18),
                          label: const Text('Replay'),
                          onPressed: () => _replayAndShow(e, {}),
                        ),
                        OutlinedButton.icon(
                          icon: const Icon(Icons.compare_arrows, size: 18),
                          label: const Text('vs 30mm voxels'),
                          onPressed: () => _replayAndShow(e, {
                            'voxelSize': 0.03,
                          }),
                        ),
                        OutlinedButton.icon(
                          icon: const Icon(Icons.ios_share, size: 18),
                          label: const Text('Share'),
                          onPressed: () => Share.shareXFiles(
                            [XFile(e.file.path)],
                            subject: 'Structura STR1 recording',
                          ),
                        ),
                        OutlinedButton.icon(
                          icon: const Icon(Icons.delete_outline, size: 18),
                          label: const Text('Delete'),
                          onPressed: () => _confirmDelete(e),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
      ],
    );
  }

  Future<void> _replayAndShow(
    _RecordingEntry e,
    Map<String, Object?> overrides,
  ) async {
    final messenger = ScaffoldMessenger.of(context);
    messenger.showSnackBar(const SnackBar(content: Text('Replaying…')));
    try {
      final outcome = await _replay(e.file.path, overrides: overrides);
      if (!mounted) return;
      final label = overrides.isEmpty
          ? 'BASELINE'
          : 'VARIANT ${overrides.entries.map((k) => '${k.key}=${k.value}').join(', ')}';
      final isBaseline = overrides.isEmpty;
      final text = '${e.file.path.split('/').skip(4).join('/')}\n$label\n'
          '${_summarize(outcome)}';
      final previous = isBaseline ? null : _lastBaselineReport;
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
                  const Text(
                    'Baseline was:',
                    style: TextStyle(fontSize: 12, color: Colors.white38),
                  ),
                  Text(
                    previous,
                    style: const TextStyle(fontSize: 12, color: Colors.white54),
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
      setState(() {
        if (isBaseline) _lastBaselineReport = text;
      });
    } on CaptureFailure catch (f) {
      messenger.showSnackBar(
        SnackBar(content: Text('Replay failed: ${f.explanation}')),
      );
    } catch (err) {
      messenger.showSnackBar(
        SnackBar(content: Text('Replay failed: $err')),
      );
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
