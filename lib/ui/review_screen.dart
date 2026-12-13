import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../export/report_pdf.dart';
import '../model/capture_report.dart';
import '../model/scan.dart';
import '../review/review_bundle.dart';
import '../storage/scan_store.dart';
import 'mesh_view.dart';
import 'review_bundle_sheet.dart';
import 'theme.dart';

/// How the post-capture review was closed — the capture screen acts on it
/// (`done` → finalize the session and return to the library, `scanAgain` →
/// finalize then restart capture, `discarded` → nothing kept; the scan has
/// already been deleted, `continueScanning` → back to the LIVE capture on
/// the SAME checkpoint session). There is deliberately NO save: the app
/// auto-saves before this screen opens.
enum ReviewResult { done, scanAgain, discarded, continueScanning }

/// Post-capture review, shown after a scan is processed and before the user
/// returns to the library. Two tabs: the 3D viewport (reusing the viewer's
/// [MeshView]) and a Report tab with only measured facts from the session's
/// diagnostics — "—" wherever a value was never measured.
///
/// With [canContinue] the scan was a CHECKPOINT: the session is still live,
/// and the prominent "Continue scanning" action pops
/// [ReviewResult.continueScanning] so the user can keep the same scan going.
class ReviewScreen extends StatefulWidget {
  const ReviewScreen({
    super.key,
    required this.scan,
    this.canContinue = false,
  });

  final Scan scan;

  /// True when the capture screen beneath this route still holds a LIVE
  /// checkpoint session (Finish saved + reviewed the scan but the camera,
  /// ARCore session and voxel grid are still running). Only then is the
  /// "Continue scanning" action shown — never a disabled button promising
  /// something unavailable.
  final bool canContinue;

  @override
  State<ReviewScreen> createState() => _ReviewScreenState();
}

class _ReviewScreenState extends State<ReviewScreen>
    with TickerProviderStateMixin {
  late final TabController _tabs = TabController(length: 2, vsync: this);
  late final CaptureReport _report = CaptureReport.fromScan(widget.scan);

  /// Cloud-only scans have no triangles to shade — start in points mode
  /// (same honesty as the viewer screen).
  late ShadeMode _mode =
      widget.scan.mesh.isEmpty ? ShadeMode.points : ShadeMode.solid;

  /// Bumped to recreate the [MeshView], whose fresh state starts at the
  /// FOV-fit framing — the fit-to-model control.
  int _fitNonce = 0;

  /// One-shot guard for leaving this route: Done, Scan Again and Continue
  /// scanning (and the confirmed Discard) all pop through [_pop], and a
  /// double tap must never pop TWO routes. Set by the first pop; the whole
  /// route is going away, so the guard never needs to reset.
  bool _popped = false;

  /// True while the review-bundle export is building the zip / talking to
  /// the native folder picker — the toolbar icon swaps to a spinner so the
  /// screen never looks frozen.
  bool _exporting = false;

  /// True while the PDF report export is rendering + building + saving — the
  /// toolbar swaps to the same spinner, so two exports never run confused.
  bool _exportingPdf = false;

  /// The PDF builder used by [_exportPdfReport]. Assignable so tests can
  /// simulate a build failure without native code.
  @visibleForTesting
  CaptureReportPdfBuilder pdfBuilder = buildCaptureReportPdf;

  @override
  void dispose() {
    _tabs.dispose();
    super.dispose();
  }

  /// True while the Discard confirmation dialog is up. Set synchronously
  /// before the dialog is awaited, so two taps on Discard in the same frame
  /// open exactly ONE dialog (a stacked second one would survive the first
  /// pop). Released on the dialog's every exit path.
  bool _discardDialogOpen = false;

  Future<void> _discard() async {
    if (_discardDialogOpen) return;
    _discardDialogOpen = true;
    bool? confirmed;
    try {
      confirmed = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Discard this scan?'),
          content: const Text(
            'The mesh, point cloud and report are deleted permanently. '
            'This cannot be undone.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: Theme.of(ctx).colorScheme.error,
                foregroundColor: Theme.of(ctx).colorScheme.onError,
              ),
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('Discard'),
            ),
          ],
        ),
      );
    } finally {
      _discardDialogOpen = false;
    }
    if (confirmed != true || !mounted) return;
    try {
      await ScanStore.delete(widget.scan.id);
    } catch (e) {
      // `ScanStore.delete` no-ops for a scan that was never saved
      // (unsaved / simulated), so a throw here is a REAL failure — the
      // scan exists (or existed) on disk and could not be removed. Popping
      // `discarded` then would promise a deletion that did not happen.
      // Only a scan that is verifiably GONE counts as "nothing to delete";
      // anything else — including an inconclusive check — shows the error
      // and keeps the screen up.
      var gone = false;
      try {
        gone = !await ScanStore.scanExists(widget.scan.id);
      } catch (_) {
        gone = false; // inconclusive — fail safe, do not pop
      }
      if (!mounted) return;
      if (gone) {
        _pop(ReviewResult.discarded);
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Could not delete the scan: $e')),
      );
      return;
    }
    if (!mounted) return;
    _pop(ReviewResult.discarded);
  }

  /// Leave the review with [result] — one-shot: a double tap on Done /
  /// Scan Again / Continue scanning pops exactly one route (the second
  /// call is dropped once the first pop has begun).
  void _pop(ReviewResult result) {
    if (_popped) return;
    _popped = true;
    Navigator.of(context).pop(result);
  }

  /// System back / the AppBar back arrow: the scan is already saved on disk,
  /// so leaving is a choice between outcomes, not a dismissal. The safer
  /// reading of an ambiguous back gesture is Done-with-confirmation — "Finish
  /// and keep this scan?" — because it keeps the work; Discard remains
  /// available explicitly. Returns true when the user chose to finish.
  Future<bool> _confirmBackAsDone() async {
    final done = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Finish and keep this scan?'),
        content: const Text(
          'The scan is saved. Going back ends the capture session and keeps '
          'this scan in your library.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('Stay in review'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('Done'),
          ),
        ],
      ),
    );
    return done ?? false;
  }

  /// Toolbar export flow (shared with the home card action): sheet → build
  /// → native folder picker → result snackbar, with the toolbar icon spinning
  /// for the busy phase.
  Future<void> _exportBundle() => runReviewBundleExport(
        context,
        widget.scan,
        onBusy: (running) {
          if (mounted) setState(() => _exporting = running);
        },
      );

  /// "Export PDF report" action: ask whether the scan's GPS position may be
  /// printed (the SAME opt-in switch the review bundle uses — off by
  /// default, disabled without a geotag), then render the mesh preview
  /// (best-effort — a render failure costs the image, not the report), build
  /// the PDF from the SAME [CaptureReport] the Report tab shows, hand it to
  /// the native folder picker like the review bundle, and report the outcome
  /// in a snackbar. Every step is guarded: an error never leaves the screen
  /// stuck, and nothing touches the context after an await without a
  /// [mounted] check. Dismissing the ask exports nothing.
  Future<void> _exportPdfReport() async {
    if (_exportingPdf) return;
    setState(() => _exportingPdf = true);
    try {
      // Location is opt-in for exports, exactly like the review bundle: the
      // ask comes FIRST (a dismissal cancels the whole export, quietly).
      final includeLocation = await _askPdfIncludeLocation();
      if (includeLocation == null || !mounted) return;

      // Best-effort preview: off-screen render of the same mesh the 3D tab
      // shows. Bounded so a wedged renderer cannot hold the spinner forever;
      // any failure just means the PDF ships without the image.
      final hasGeometry = !widget.scan.mesh.isEmpty ||
          (widget.scan.pointCloud?.isEmpty == false);
      Uint8List? previewPng;
      if (hasGeometry) {
        try {
          previewPng = await renderScanToPng(widget.scan)
              .timeout(const Duration(seconds: 5));
        } catch (_) {
          previewPng = null;
        }
      }

      final bytes = await pdfBuilder(
        _report,
        previewPng: previewPng,
        scanName: widget.scan.name,
        createdAt: widget.scan.createdAt,
        includeLocation: includeLocation,
      );
      if (!mounted) return;

      final suggestedName = captureReportPdfFileName(widget.scan.name);
      final result = await ReviewBundleExporter.export(
        bytes: bytes,
        suggestedName: suggestedName,
      );
      if (!mounted) return;

      final message = result == null
          ? 'Export cancelled'
          : 'Saved ${result['fileName'] ?? suggestedName} '
              'to ${result['folderName'] ?? 'the chosen folder'}';
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(message)));
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Could not export PDF: $e')),
      );
    } finally {
      if (mounted) setState(() => _exportingPdf = false);
    }
  }

  /// The PDF's location ask: the same "Include GPS location" switch the
  /// review bundle sheet uses — off by default, disabled (with an honest
  /// "No location recorded") when the scan carries no geotag. Resolves
  /// true/false on confirm, null when the sheet was dismissed (nothing is
  /// built or written).
  Future<bool?> _askPdfIncludeLocation() {
    final hasGeo = widget.scan.geo != null;
    var include = false;
    final tt = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    return showModalBottomSheet<bool>(
      context: context,
      builder: (sheetContext) => StatefulBuilder(
        builder: (context, setSheetState) => SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(
              Insets.l,
              Insets.m,
              Insets.l,
              Insets.l,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        'Export PDF report',
                        style: tt.titleLarge
                            ?.copyWith(fontWeight: FontWeight.w700),
                      ),
                    ),
                    // Close affordance: pops null — nothing is built or
                    // written (same as the review bundle's sheet).
                    IconButton(
                      onPressed: () => Navigator.of(sheetContext).pop(),
                      tooltip: 'Close',
                      icon: const Icon(Icons.close),
                    ),
                  ],
                ),
                Text(
                  'Choose whether the report includes the scan’s GPS '
                  'position.',
                  style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                ),
                // The SAME opt-in the review bundle's sheet offers.
                SwitchListTile(
                  value: include,
                  onChanged: hasGeo
                      ? (v) => setSheetState(() => include = v)
                      : null,
                  contentPadding: EdgeInsets.zero,
                  secondary: Icon(
                    hasGeo ? Icons.location_on : Icons.location_off_outlined,
                  ),
                  title: const Text('Include GPS location'),
                  subtitle: Text(
                    hasGeo
                        ? "Adds the scan's GPS position to the report"
                        : 'No location recorded',
                    style: TextStyle(color: cs.onSurfaceVariant),
                  ),
                ),
                FilledButton(
                  onPressed: () => Navigator.of(sheetContext).pop(include),
                  child: const Text(
                    'Build PDF',
                    textAlign: TextAlign.center,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return PopScope<Object?>(
      // The system back gesture (and the AppBar arrow, which uses maybePop)
      // must never silently pick an outcome on the user's behalf: intercept
      // the pop and ask. Programmatic pops (the buttons below) pop with an
      // explicit result and are not affected by canPop.
      canPop: false,
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop) return;
        if (await _confirmBackAsDone() && mounted) {
          _pop(ReviewResult.done);
        }
      },
      child: Scaffold(
        appBar: AppBar(
          title: const Text('Review scan'),
          actions: [
            if (_exporting || _exportingPdf)
              const Padding(
                padding: EdgeInsets.all(16),
                child: SizedBox(
                  width: 20,
                  height: 20,
                  child: CircularProgressIndicator(strokeWidth: 2.5),
                ),
              )
            else ...[
              Semantics(
                button: true,
                label: 'Export PDF report',
                child: IconButton(
                  onPressed: _exportPdfReport,
                  tooltip: 'Export PDF report',
                  icon: const Icon(Icons.picture_as_pdf),
                ),
              ),
              Semantics(
                button: true,
                label: 'Export review bundle',
                child: IconButton(
                  onPressed: _exportBundle,
                  tooltip: 'Export review bundle',
                  icon: const Icon(Icons.ios_share),
                ),
              ),
            ],
          ],
          bottom: TabBar(
            controller: _tabs,
            tabs: const [
              Tab(icon: Icon(Icons.view_in_ar), text: '3D'),
              Tab(icon: Icon(Icons.fact_check_outlined), text: 'Report'),
            ],
          ),
        ),
        body: TabBarView(
          controller: _tabs,
          children: [
            _buildViewportTab(context),
            _buildReportTab(context),
          ],
        ),
      ),
    );
  }

  // ── 3D tab ────────────────────────────────────────────────────────────────

  Widget _buildViewportTab(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final meshAvailable = !widget.scan.mesh.isEmpty;
    return Column(
      children: [
        Expanded(
          child: Stack(
            children: [
              Positioned.fill(
                child: Container(
                  margin: const EdgeInsets.all(Insets.m),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(
                      color: cs.onSurface.withValues(alpha: 0.12),
                    ),
                  ),
                  child: MeshView(
                    key: ValueKey('mesh-fit-$_fitNonce'),
                    scan: widget.scan,
                    mode: _mode,
                  ),
                ),
              ),
              // Honest badge for depth-from-motion captures only.
              if (widget.scan.quality == CaptureQuality.depthFromMotion)
                Positioned(
                  top: Insets.l,
                  left: Insets.l,
                  child: Semantics(
                    label: 'Approximate geometry: captured with depth from '
                        'motion, not a depth sensor',
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: Insets.s,
                        vertical: 4,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.55),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(color: Colors.white24),
                      ),
                      child: const Text(
                        'Approximate geometry',
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ),
                ),
              Positioned(
                top: Insets.l,
                right: Insets.l,
                child: _ShadeModeSelector(
                  mode: _mode,
                  meshAvailable: meshAvailable,
                  onChanged: (m) => setState(() => _mode = m),
                ),
              ),
              Positioned(
                bottom: Insets.l,
                left: Insets.l,
                child: _ViewportPillButton(
                  tooltip: 'Fit model to view',
                  semanticsLabel: 'Fit model to view',
                  icon: Icons.center_focus_strong,
                  onPressed: () => setState(() => _fitNonce++),
                ),
              ),
            ],
          ),
        ),
        _buildBottomActions(context),
      ],
    );
  }

  // ── Report tab ────────────────────────────────────────────────────────────

  Widget _buildReportTab(BuildContext context) {
    final r = _report;
    final session = r.session;
    final frames = r.frames;
    final depth = r.depth;
    return SingleChildScrollView(
      padding:
          const EdgeInsets.fromLTRB(Insets.m, Insets.m, Insets.m, Insets.m),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _Section(
            title: 'Capture',
            rows: [
              _Row('Technology', r.technologyLabel),
              _Row('Preset', r.presetCaption ?? CaptureReport.unavailable),
              _Row('Camera', r.camera?.summary ?? CaptureReport.unavailable),
              _Row(
                'Session duration',
                CaptureReport.formatClock(session?.durationMs),
              ),
              _Row(
                'Tracked time',
                CaptureReport.formatSeconds(session?.trackingMs),
              ),
              _Row(
                'Tracking losses',
                CaptureReport.formatCount(session?.trackingLostTransitions),
              ),
            ],
          ),
          _Section(
            title: 'Frames',
            rows: [
              _Row('Acquired', CaptureReport.formatCount(frames?.acquired)),
              _Row(
                'Fresh depth',
                CaptureReport.formatCount(frames?.fresh),
              ),
              _Row('Submitted', CaptureReport.formatCount(frames?.submitted)),
              _Row('Integrated', CaptureReport.formatCount(frames?.integrated)),
              _Row(
                'Dropped (queue full)',
                CaptureReport.formatCount(frames?.droppedQueueFull),
              ),
              _Row(
                'Dropped (no buffer)',
                CaptureReport.formatCount(frames?.droppedNoBuffer),
              ),
              _Row('Failed', CaptureReport.formatCount(frames?.failedFrames)),
            ],
            children: [
              // Counters are an Android plugin feature — on iOS (and old
              // files) the section is dashes, and the report says why.
              if (frames == null) const _Note(CaptureReport.androidCountersNote),
            ],
          ),
          _Section(
            title: 'Geometry',
            rows: [
              _Row('Points', CaptureReport.formatCount(r.pointCount)),
              _Row('Triangles', CaptureReport.formatCount(r.triangleCount)),
              _Row(
                'Structural planes',
                CaptureReport.formatCount(r.planeCount),
              ),
              _Row(
                'Voxel grid fill',
                CaptureReport.formatRatio01(r.voxelFill),
              ),
            ],
          ),
          _Section(
            title: 'Depth',
            rows: [
              _Row(
                'Mean depth',
                CaptureReport.formatMeters(depth?.meanDepthMeters),
              ),
              _Row(
                'Max depth',
                CaptureReport.formatMeters(depth?.maxDepthMeters),
              ),
              _Row(
                'Depth time',
                CaptureReport.formatSeconds(session?.depthMs),
              ),
              _Row(
                'Fresh depth frames',
                CaptureReport.formatCount(session?.freshDepthFrames),
              ),
              _Row(
                'Confidence-gated pixels',
                CaptureReport.formatCount(depth?.confidenceGated),
              ),
              _Row(
                'Frames without confidence',
                CaptureReport.formatCount(depth?.framesNoConfidence),
              ),
            ],
          ),
          _Section(
            title: 'Dimensions',
            rows: [
              _Row(
                'Bounding box (all points)',
                CaptureReport.formatDimensions(r.dimensionsMeters),
              ),
            ],
            children: [
              if (r.dimensionsMeters != null && r.approximateDimensions)
                const _Note(
                  'approximate — measured from depth-from-motion capture',
                ),
            ],
          ),
          _Section(
            title: 'Accuracy',
            rows: [
              _Row(
                'Wall flatness',
                r.wallFlatnessSummary ?? CaptureReport.unavailable,
              ),
              _Row(
                'Floor tilt',
                CaptureReport.formatDegrees(r.roomMeasurements?.floorTiltDeg),
              ),
              _Row(
                'Ceiling tilt',
                CaptureReport.formatDegrees(
                  r.roomMeasurements?.ceilingTiltDeg,
                ),
              ),
              _Row(
                'Right angles',
                r.rightAngleSummary ?? CaptureReport.unavailable,
              ),
              for (final span in r.wallSpanSummaries)
                _Row('Wall to wall', span),
              _Row('Loop check', r.loopSummary),
              _Row('Scale', r.scaleStatus),
              // Span accuracy check (plan I03): control/check spans with
              // tape vs scan lengths and signed differences, the number of
              // withheld spans, and the verdict — "not checked" when fewer
              // than two check spans were withheld. Same rows the PDF
              // prints.
              for (final row in r.accuracySpanRows) _Row(row.$1, row.$2),
              // Loop seam from STORED POSES (iPhone data seam): only when a
              // seam was measurable, with its method stated. Null on every
              // scan today — no build stores poses yet.
              if (r.loopSeamSummary != null) _Row('Loop seam', r.loopSeamSummary!),
              _Row(
                'Depth usable (share of tracked time)',
                CaptureReport.formatRatio01(r.depthAvailability),
              ),
              // Vector objects (flag ON only): one honest row per fitted
              // plane + the summary line — the same values the PDF prints.
              for (final v in r.vectorRows) _Row(v.label, v.value),
              if (r.vectorSummary != null)
                _Row('Vector objects', r.vectorSummary!),
              // Live fit (Phase 2): when the scan was captured with live
              // object fitting, state when it first judged the scan
              // complete — or honestly that it never did.
              if (r.liveFitSummary != null) _Row('Live fit', r.liveFitSummary!),
              // Phase 3: the provisional-objects disclosure — what was drawn
              // live was provisional and discarded; the rows above are the
              // final re-fit. Same wording the PDF prints.
              if (r.liveProvisionalSummary != null)
                _Row('Live objects', r.liveProvisionalSummary!),
              // The opt-in colour estimate (ON only): the row exists ONLY for
              // scans whose colours were neutralised — an "as seen" scan
              // shows no colour row at all, exactly as before the feature.
              if (r.colourSummary != null) _Row('Colour', r.colourSummary!),
              // Absolute coverage (I04): the three measured shares and the
              // floor/ceiling goals, only for scans that recorded them —
              // older scans show no rows at all.
              if (r.coverageSummary != null)
                _Row('Coverage', r.coverageSummary!),
              if (r.coverageGoalsSummary != null)
                _Row('Coverage goals', r.coverageGoalsSummary!),
              // The honesty note when the live-fit verdict contradicts the
              // measured shares — the verdict is reported, not changed.
            ],
            children: [
              if (r.coverageVerdictNote != null)
                _Note(r.coverageVerdictNote!),
            ],
          ),
          _Section(
            title: 'Geotagging',
            rows: [
              _Row('Position', r.geoSummary),
            ],
          ),
          _Section(
            title: 'Recommendations',
            rows: const [],
            children: [
              for (final rec in r.recommendations)
                _RecommendationLine(
                  text: rec,
                  isAllClear: CaptureReport.isCalmLine(rec),
                ),
            ],
          ),
        ],
      ),
    );
  }

  // ── shared bottom actions ─────────────────────────────────────────────────

  Widget _buildBottomActions(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return SafeArea(
      top: false,
      child: Padding(
        padding:
            const EdgeInsets.fromLTRB(Insets.m, Insets.s, Insets.m, Insets.s),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // A live checkpoint: the honest primary action is to go BACK to
            // the same scan. Shown only when the capture screen confirmed a
            // live session — never as a disabled promise.
            if (widget.canContinue) ...[
              Text(
                'The camera stays on until you choose Done or Discard.',
                textAlign: TextAlign.center,
                style: TextStyle(color: cs.onSurfaceVariant, fontSize: 12),
              ),
              const SizedBox(height: Insets.s),
              SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  key: const ValueKey('review_continue_scanning'),
                  onPressed: () => _pop(ReviewResult.continueScanning),
                  icon: const Icon(Icons.center_focus_strong),
                  label: const Text('Continue scanning'),
                ),
              ),
              const SizedBox(height: Insets.s),
            ],
            Row(
              children: [
                Semantics(
                  button: true,
                  label: 'Discard scan',
                  child: IconButton(
                    onPressed: _discard,
                    tooltip: 'Discard scan',
                    icon: Icon(Icons.delete_outline, color: cs.error),
                  ),
                ),
                const SizedBox(width: Insets.xs),
                Expanded(
                  child: OutlinedButton(
                    onPressed: () => _pop(ReviewResult.scanAgain),
                    child:
                        const Text('Scan Again', textAlign: TextAlign.center),
                  ),
                ),
                const SizedBox(width: Insets.s),
                Expanded(
                  child: FilledButton(
                    onPressed: () => _pop(ReviewResult.done),
                    child: const Text('Done', textAlign: TextAlign.center),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

// ── viewport overlay controls ───────────────────────────────────────────────

/// Compact vertical shade-mode toggle over the viewport — the viewer screen's
/// selector behaviour rebuilt on [MeshView]'s public `mode` parameter (the
/// viewer's own widget is private to viewer_screen.dart). Sits on the
/// always-dark render canvas, so its overlay chrome stays dark in both themes.
class _ShadeModeSelector extends StatelessWidget {
  const _ShadeModeSelector({
    required this.mode,
    required this.meshAvailable,
    required this.onChanged,
  });

  final ShadeMode mode;
  final bool meshAvailable;
  final ValueChanged<ShadeMode> onChanged;

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.5),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: Colors.white12),
      ),
      padding: const EdgeInsets.all(4),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final m in ShadeMode.values)
            Tooltip(
              message: !meshAvailable && m != ShadeMode.points
                  ? '${m.label} — needs a mesh'
                  : '${m.label} shading',
              child: IconButton(
                visualDensity: VisualDensity.compact,
                iconSize: 20,
                color: m == mode
                    ? const Color(0xFF4CC2FF)
                    : (!meshAvailable && m != ShadeMode.points
                        ? Colors.white24
                        : Colors.white54),
                onPressed: (!meshAvailable && m != ShadeMode.points)
                    ? null
                    : () => onChanged(m),
                icon: Icon(m.icon),
              ),
            ),
        ],
      ),
    );
  }
}

/// A circular dark-pill icon button used for viewport controls (fit-to-model).
class _ViewportPillButton extends StatelessWidget {
  const _ViewportPillButton({
    required this.tooltip,
    required this.semanticsLabel,
    required this.icon,
    required this.onPressed,
  });

  final String tooltip;
  final String semanticsLabel;
  final IconData icon;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      label: semanticsLabel,
      child: Tooltip(
        message: tooltip,
        child: Material(
          color: Colors.black.withValues(alpha: 0.5),
          shape: const CircleBorder(side: BorderSide(color: Colors.white12)),
          child: InkWell(
            customBorder: const CircleBorder(),
            onTap: onPressed,
            child: Padding(
              padding: const EdgeInsets.all(10),
              child: Icon(icon, size: 20, color: Colors.white70),
            ),
          ),
        ),
      ),
    );
  }
}

// ── report rows ─────────────────────────────────────────────────────────────

/// A titled group of measured facts on a card.
class _Section extends StatelessWidget {
  const _Section({
    required this.title,
    required this.rows,
    this.children = const <Widget>[],
  });

  final String title;
  final List<_Row> rows;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final tt = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    return Card(
      margin: const EdgeInsets.only(bottom: Insets.s),
      child: Padding(
        padding: const EdgeInsets.all(Insets.s),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              title,
              style: tt.titleSmall?.copyWith(
                color: cs.primary,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: Insets.xs),
            for (final row in rows) row.build(context),
            ...children,
          ],
        ),
      ),
    );
  }
}

/// One measured fact: label on the left, value on the right. Long values wrap
/// instead of overflowing (narrow screens, large text scales).
class _Row {
  const _Row(this.label, this.value);

  final String label;
  final String value;

  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Text(
              label,
              style: TextStyle(color: cs.onSurfaceVariant, fontSize: 13),
            ),
          ),
          const SizedBox(width: Insets.s),
          Flexible(
            child: Text(
              value,
              textAlign: TextAlign.right,
              style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
            ),
          ),
        ],
      ),
    );
  }
}

/// A muted full-width footnote inside a section (e.g. "approximate" caveat).
class _Note extends StatelessWidget {
  const _Note(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(top: 2),
      child: Text(
        text,
        style: TextStyle(color: cs.onSurfaceVariant, fontSize: 12),
      ),
    );
  }
}

/// One recommendation line, with a calm check when nothing was wrong.
class _RecommendationLine extends StatelessWidget {
  const _RecommendationLine({required this.text, required this.isAllClear});

  final String text;
  final bool isAllClear;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            isAllClear ? Icons.check_circle_outline : Icons.info_outline,
            size: 18,
            color: isAllClear ? cs.primary : cs.secondary,
          ),
          const SizedBox(width: Insets.xs),
          Expanded(
            child:
                Text(text, style: const TextStyle(fontSize: 13, height: 1.3)),
          ),
        ],
      ),
    );
  }
}
