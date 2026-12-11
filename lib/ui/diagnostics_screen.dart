import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform;
import 'package:flutter/material.dart';

import '../capture/capture_channel.dart';
import '../capture/self_test.dart';
import 'recordings_panel.dart';
import 'theme.dart';

/// On-device diagnostics: capability checks plus the staged fusion self-test.
///
/// The point is honest localization — when scans come out unusable, this
/// screen turns "unusable, unknown why" into a named failing stage
/// (back-projection → fusion-integration → mesh-extraction → codec) or
/// proves the input (the depth and pose the AR session reports on that
/// scene) is the problem.
class DiagnosticsScreen extends StatefulWidget {
  const DiagnosticsScreen({super.key});

  @override
  State<DiagnosticsScreen> createState() => _DiagnosticsScreenState();
}

class _DiagnosticsScreenState extends State<DiagnosticsScreen> {
  SelfTestOutcome? _outcome;
  bool _running = false;

  Future<void> _run() async {
    setState(() => _running = true);
    final o = await CaptureChannel.instance.runSelfTest();
    if (mounted) {
      setState(() {
        _outcome = o;
        _running = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final o = _outcome;
    return Scaffold(
      appBar: AppBar(title: const Text('Diagnostics')),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(Insets.l),
          children: [
            Text(
              'Is the scan pipeline healthy on THIS device?',
              style: Theme.of(context)
                  .textTheme
                  .titleMedium
                  ?.copyWith(fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: Insets.xs),
            Text(
              'The self-test fuses a synthetic ASYMMETRIC box (0.42 × 0.17 × '
              '0.29 m, off-centre) through the real TSDF pipeline — no camera '
              'involved — from poses with yaw, pitch and roll, and reports each '
              'stage’s error against ground truth. It runs for a few seconds.',
              style: TextStyle(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
                fontSize: 13,
              ),
            ),
            const SizedBox(height: Insets.s),
            Text(
              'What a PASS means — and what it does not: a pass proves the '
              'pipeline maths is correct on IDEAL synthetic input. It does NOT '
              'prove that the depth and tracking your phone really reports on '
              'your scene are good, and a pass with bad real scans is NOT '
              'evidence that the sensor is at fault. Evaluate real input with '
              'a frame recording (opt-in on the capture screen) replayed '
              'through the production pipeline, and a known-size target.',
              style: TextStyle(
                color: Theme.of(context).colorScheme.secondary,
                fontSize: 13,
              ),
            ),
            const SizedBox(height: Insets.l),
            if (o?.device case final DeviceDiagnostics d) ...[
              _DeviceChecksCard(d: d),
              const SizedBox(height: Insets.l),
            ],
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                onPressed: _running ? null : _run,
                icon: _running
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.fact_check_outlined),
                label: Text(_running ? 'Running…' : 'Run fusion self-test'),
              ),
            ),
            const SizedBox(height: Insets.l),
            if (_running)
              Text(
                'Integrating 8 synthetic orbit frames at 5 mm voxels…',
                textAlign: TextAlign.center,
                style: TextStyle(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                  fontSize: 13,
                ),
              ),
            if (o != null && !o.ran)
              _ErrorCard(error: o.error ?? 'Unknown error'),
            if (o?.ran ?? false)
              _ReportView(report: o!.report!, durationMs: o.durationMs),
            const SizedBox(height: Insets.l),
            Divider(
              color: Theme.of(context)
                  .colorScheme
                  .onSurface
                  .withValues(alpha: 0.12),
            ),
            const SizedBox(height: Insets.s),
            const RecordingsPanel(),
          ],
        ),
      ),
    );
  }
}

/// Success hue readable on both themes: the vivid green the dark look was
/// designed with on dark surfaces, and a darkened same-hue shade (≈4:1 on
/// light surfaces) for daylight. Warnings and errors use the theme's
/// [ColorScheme.secondary] / [ColorScheme.error], which each theme already
/// picks for contrast on its own surfaces.
Color _successColor(BuildContext context) =>
    Theme.of(context).brightness == Brightness.light
        ? const Color(0xFF1E8A5A)
        : const Color(0xFF33CC88);

/// Capability checks from the platform — read these first. A red stage below
/// means the fusion code; a red capability row means the device.
class _DeviceChecksCard extends StatelessWidget {
  const _DeviceChecksCard({required this.d});
  final DeviceDiagnostics d;

  @override
  Widget build(BuildContext context) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(Insets.m),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'Device',
              style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: Insets.s),
            _checkRow(context, 'Model', d.model, null),
            _checkRow(context, 'OS', d.android, null),
            // The same reported capability, named after the AR framework the
            // running platform actually uses.
            _checkRow(
              context,
              defaultTargetPlatform == TargetPlatform.iOS ? 'ARKit' : 'ARCore',
              d.arcoreSupported ? 'supported' : 'not supported',
              d.arcoreSupported,
            ),
            _checkRow(
              context,
              'Depth API',
              d.depthModeSupported
                  ? 'available'
                  : 'unavailable — scans can’t work here',
              d.depthModeSupported,
            ),
          ],
        ),
      ),
    );
  }

  Widget _checkRow(
    BuildContext context,
    String label,
    String value,
    bool? ok,
  ) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        children: [
          SizedBox(
            width: 92,
            child: Text(
              label,
              style: TextStyle(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
                fontSize: 13,
              ),
            ),
          ),
          Expanded(
            child: Text(value, style: const TextStyle(fontSize: 13)),
          ),
          if (ok != null)
            Icon(
              ok ? Icons.check_circle : Icons.error_outline,
              color: ok ? _successColor(context) : Theme.of(context).colorScheme.secondary,
              size: 18,
            ),
        ],
      ),
    );
  }
}

class _ErrorCard extends StatelessWidget {
  const _ErrorCard({required this.error});
  final String error;

  @override
  Widget build(BuildContext context) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(Insets.m),
        child: Row(
          children: [
            Icon(
              Icons.report_outlined,
              color: Theme.of(context).colorScheme.secondary,
            ),
            const SizedBox(width: Insets.m),
            Expanded(
              child: Text(
                'Self-test could not run: $error',
                style: TextStyle(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                  fontSize: 13,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// The staged results table: one row per pipeline stage, pass/fail at a
/// glance, millimetre numbers for the record.
class _ReportView extends StatelessWidget {
  const _ReportView({required this.report, required this.durationMs});
  final SelfTestReport report;
  final int durationMs;

  @override
  Widget build(BuildContext context) {
    final success = _successColor(context);
    final warning = Theme.of(context).colorScheme.secondary;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Card(
          child: Padding(
            padding: const EdgeInsets.all(Insets.m),
            child: Row(
              children: [
                Icon(
                  report.passed
                      ? Icons.verified_outlined
                      : Icons.warning_amber_outlined,
                  color: report.passed ? success : warning,
                  size: 34,
                ),
                const SizedBox(width: Insets.m),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        report.passed ? 'Pipeline PASSED' : 'Pipeline FAILED',
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                          color: report.passed ? success : warning,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        '${report.vertices} verts / ${report.triangles} tris · '
                        '${report.voxelMm.toStringAsFixed(0)} mm voxels · '
                        '${(durationMs / 1000).toStringAsFixed(1)} s',
                        style: TextStyle(
                          color: Theme.of(context).colorScheme.onSurfaceVariant,
                          fontSize: 13,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: Insets.s),
        ...report.stages.map((s) => _stageCard(context, s)),
      ],
    );
  }

  Widget _stageCard(BuildContext context, SelfTestStage s) {
    return Card(
      margin: const EdgeInsets.symmetric(vertical: 4),
      child: ListTile(
        leading: Icon(
          s.pass ? Icons.check_circle_outline : Icons.cancel_outlined,
          color: s.pass
              ? _successColor(context)
              : Theme.of(context).colorScheme.error,
        ),
        title: Text(
          s.name,
          style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
        ),
        subtitle: Text(
          s.detail,
          style: TextStyle(
            color: Theme.of(context).colorScheme.onSurfaceVariant,
            fontSize: 12,
          ),
        ),
        trailing: Text(
          'rms ${_fmtMm(s.rmsMm)} mm\nmax ${_fmtMm(s.maxMm)} mm',
          textAlign: TextAlign.right,
          style: TextStyle(
            color: s.pass
                ? Theme.of(context).colorScheme.onSurfaceVariant
                : Theme.of(context).colorScheme.error,
            fontSize: 12,
          ),
        ),
      ),
    );
  }

  /// Maths-noise stages read as "0.00" at 2 decimals — scale the decimals
  /// down (4 → 6) so every stage reports a visible measured value.
  String _fmtMm(double v) {
    final a = v.abs();
    if (a == 0 || a >= 0.01) return v.toStringAsFixed(2);
    if (a >= 0.0001) return v.toStringAsFixed(4);
    return v.toStringAsFixed(6);
  }
}
