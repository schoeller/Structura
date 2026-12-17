import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:vector_math/vector_math_64.dart' as vm;

import '../ar/ar_service.dart';
import '../export/export_service.dart';
import '../export/exporters.dart';
import '../mesh/dedrift.dart';
import '../mesh/regularize.dart';
import '../mesh/scan_processor.dart';
import '../mesh/straighten.dart';
import '../model/scan.dart';
import '../storage/scan_store.dart';
import '../vectorize/persistence.dart';
import '../vectorize/plane_objects.dart';
import 'export_location_sheet.dart';
import 'mesh_view.dart';
import 'planar_completion.dart';
import 'theme.dart';

/// Post-capture: view the scan, read its measured dimensions, optimize it against
/// a triangle budget, and export/share/save. The 3D viewport itself is a GL
/// widget (mesh_view.dart); this screen is the surrounding controls.
class ViewerScreen extends StatefulWidget {
  const ViewerScreen({
    super.key,
    required this.scan,
    this.ar,
    this.export,
  });
  final Scan scan;

  /// Injectable AR service — widget tests stub availability this way instead
  /// of mocking platform channels. Null → the real service.
  final ArService? ar;

  /// Injectable export service — tests point temp-file writes at a temp dir via
  /// the path-provider mock; injecting here is the alternative seam.
  final ExportService? export;

  @override
  State<ViewerScreen> createState() => _ViewerScreenState();
}

class _ViewerScreenState extends State<ViewerScreen> {
  late final Scan _scan = widget.scan;
  late final ExportService _export = widget.export ?? ExportService();
  late final ArService _ar = widget.ar ?? ArService(_export);
  bool _busy = false;
  bool _measure = false;

  /// Planar completion (viewer only, default OFF): translucent surfaces over
  /// the fitted plane objects so the scan's gaps are visible. Inferred, never
  /// scanned geometry — and never persisted: the state lives in this screen's
  /// memory alone (there is no viewer-switch preference to store it in — the
  /// ScanStore settings file is for capture-screen switches only), so it
  /// resets when the viewer is reopened and never touches the disk.
  bool _planarCompletion = false;

  /// "View in AR" availability, checked when the viewer opens and re-checked
  /// whenever processing changes the mesh. Null until the first check lands —
  /// the button stays disabled until then (never enabled on a guess: it must
  /// not let the user tap into a guaranteed failure).
  ArAvailability? _arAvailability;

  @override
  void initState() {
    super.initState();
    _refreshArAvailability();
    _refreshStraightenBackup();
  }

  void _refreshArAvailability() {
    _ar.checkAvailability(_scan).then((a) {
      if (mounted) setState(() => _arAvailability = a);
    }).catchError((Object _) {
      if (mounted) {
        setState(() => _arAvailability = ArAvailability.platformUnsupported);
      }
    });
  }

  /// Whether a saved straighten backup exists on disk (the Undo affordance
  /// also works in-session via [_preStraighten]). Checked on open and after
  /// every straighten/undo.
  bool _diskStraightenBackup = false;

  void _refreshStraightenBackup() {
    ScanStore.hasStraightenBackup(_scan.id).then((exists) {
      if (mounted) setState(() => _diskStraightenBackup = exists);
    }).catchError((Object _) {
      if (mounted) setState(() => _diskStraightenBackup = false);
    });
  }

  /// Distance of the last completed measurement (metres) — the anchor for
  /// reference-distance scale calibration (§6.3).
  double? _lastMeasure;

  // Cloud-only scans (Android before meshing lands) render in points mode;
  // solid/wire/heatmap need triangles, so they start disabled.
  late ShadeMode _mode =
      _scan.mesh.isEmpty ? ShadeMode.points : ShadeMode.solid;

  /// De-drift analysis of the current mesh — non-null when duplication is worth
  /// offering to fix (the "two toilets" case). Recomputed after any mesh change.
  late DriftReport _drift = DeDrift.analyze(_scan.mesh);

  /// The scan's fitted vector objects (empty when the vectorize flag was
  /// OFF or the scan predates the sidecar).
  List<PrimitiveObject> get _vectorObjects => _scan.primitives ?? const [];

  /// The D2 road tag: mark the object at [index] as a road (or clear the
  /// tag), then persist — the sidecar's objects are re-written and the tag
  /// flows into the report and the DXF/IFC exports.
  Future<void> _setRoadTag(int index, bool tagged) async {
    final objects = List<PrimitiveObject>.of(_vectorObjects);
    if (index < 0 || index >= objects.length) return;
    final o = objects[index];
    if (tagged && !canTagAsRoad(o)) return; // ground/unclassified only
    objects[index] =
        tagged ? withVectorClass(o, VectorClass.road) : withoutRoadTag(o);
    setState(() => _scan.primitives = objects);
    try {
      await ScanStore.save(_scan);
      _toast(
        tagged
            ? 'Tagged as road — the report and exports reflect it'
            : 'Road tag removed',
      );
    } catch (_) {
      // Unsaved (simulated) scan: in-memory only is fine.
    }
  }

  /// The pre-straightening state, kept in memory when this session ran
  /// "Straighten walls" — Undo's first choice. The on-disk backup
  /// (ScanStore, `mesh.raw.stm1`) covers undo after the app restarted; an
  /// unsaved (simulated) scan has no directory and relies on this alone.
  StraightenBackup? _preStraighten;

  /// Undo is offered when the session holds the pre-straightening state or
  /// the scan directory carries one from an earlier session.
  bool get _canUndoStraighten =>
      _preStraighten != null || _diskStraightenBackup;

  /// Reference-distance scale calibration (§6.3): the user taps two points on
  /// a span whose true length they know, enters the reference, and the scan's
  /// geometry is uniformly scaled by reference/measured. The calibration is
  /// recorded (not hidden) — it's ARCore's scale error, worth knowing.
  Future<void> _calibrateScale(double measured) async {
    final controller = TextEditingController();
    final reference = await showDialog<double>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Set reference distance'),
        // Scroll with the keyboard so the confirm button stays reachable on
        // a phone, and pad by the insets the keyboard occupies.
        scrollable: true,
        content: Padding(
          padding:
              EdgeInsets.only(bottom: MediaQuery.of(context).viewInsets.bottom),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                  'You measured ${measured.toStringAsFixed(3)} m between the two '
                  'points. Enter the TRUE length of that span (e.g. a '
                  'tape-measured wall or a standard door width).'),
              const SizedBox(height: Insets.m),
              TextField(
                controller: controller,
                autofocus: true,
                keyboardType:
                    const TextInputType.numberWithOptions(decimal: true),
                decoration: const InputDecoration(
                  labelText: 'True length (m)',
                  hintText: 'e.g. 0.9 for a door leaf',
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            style: TextButton.styleFrom(minimumSize: const Size(64, 44)),
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(minimumSize: const Size(64, 44)),
            onPressed: () {
              final v = double.tryParse(controller.text.replaceAll(',', '.'));
              if (v != null && v > 0) Navigator.of(context).pop(v);
            },
            child: const Text('Calibrate'),
          ),
        ],
      ),
    );
    if (reference == null || reference <= 0 || !mounted) return;

    final factor = reference / measured;
    // Scale ALL geometry consistently (about the world origin): mesh, cloud
    // AND the ARCore plane products (centres + world-space polygons) — a
    // calibration that moves the mesh but leaves the plane outlines behind
    // would make the two structural products disagree. [Scan.scaledBy]
    // owns the rule: the shared mesh/cloud positions buffer of today's
    // mesh-derived clouds is scaled ONCE, not once per consumer. The fitted
    // objects are in metres of the fit (offset, centroid, outline) and are
    // scaled with the geometry by the same call, so the export-time claims
    // and exports tested against the scaled cloud keep holding away from
    // the origin too.
    final scaled = _scan.scaledBy(factor);
    setState(() {
      _scan.mesh = scaled.mesh;
      _scan.pointCloud = scaled.pointCloud;
      _scan.planes = scaled.planes;
      // The fitted objects scale with the geometry, by the same scaledBy
      // call (null stays null):
      _scan.primitives = scaled.primitives;
      _scan.calibration = ScanCalibration(
        referenceMeters: reference,
        measuredMeters: measured,
        factor: factor,
        createdAt: DateTime.now(),
      );
      // The calibrating span is also a CONTROL span of the accuracy check
      // (plan I03): it takes part in the multi-span scale fit the report
      // shows. Recording never rescales anything — the correction above is
      // the calibration's own, unchanged behaviour.
      _scan.spans = [
        ..._scan.spans,
        MeasuredSpan(
          tapeMeters: reference,
          scanMeters: measured,
          role: SpanRole.control,
          createdAt: DateTime.now(),
        ),
      ];
      _lastMeasure = null; // the measurement was consumed by the calibration
      _drift = DeDrift.analyze(_scan.mesh);
    });
    _toast(_scan.calibration!.summary);
    // Persist when this is a saved scan; unsaved (simulated) scans stay
    // in-memory, consistent with the rename behaviour.
    try {
      await ScanStore.save(_scan);
    } catch (_) {
      // Simulated/unsaved: in-memory only is fine.
    }
  }

  /// Record the measured span as a WITHHELD CHECK span of the accuracy
  /// check (plan I03): measurement only — no calibration, no geometry
  /// change. The span tests the scale fit that the control spans define;
  /// with fewer than two of them the report states the accuracy is not
  /// checked.
  Future<void> _recordCheckSpan(double measured) async {
    final controller = TextEditingController();
    final tape = await showDialog<double>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Record check span'),
        // Scroll with the keyboard so the confirm button stays reachable on
        // a phone, and pad by the insets the keyboard occupies.
        scrollable: true,
        content: Padding(
          padding:
              EdgeInsets.only(bottom: MediaQuery.of(context).viewInsets.bottom),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text(
                  'You measured this span in the scan. Enter its TAPE '
                  'length to record a withheld check span — it is NOT used '
                  'for calibration and does not change the scan; it only '
                  'tests the scale in the report.'),
              const SizedBox(height: Insets.m),
              TextField(
                controller: controller,
                autofocus: true,
                keyboardType:
                    const TextInputType.numberWithOptions(decimal: true),
                decoration: const InputDecoration(
                  labelText: 'Tape length (m)',
                  hintText: 'e.g. 2.415 from a tape measure',
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            style: TextButton.styleFrom(minimumSize: const Size(64, 44)),
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(minimumSize: const Size(64, 44)),
            onPressed: () {
              final v = double.tryParse(controller.text.replaceAll(',', '.'));
              if (v != null && v > 0) Navigator.of(context).pop(v);
            },
            child: const Text('Record'),
          ),
        ],
      ),
    );
    if (tape == null || tape <= 0 || !mounted) return;
    setState(() {
      _scan.spans = [
        ..._scan.spans,
        MeasuredSpan(
          tapeMeters: tape,
          scanMeters: measured,
          role: SpanRole.check,
          createdAt: DateTime.now(),
        ),
      ];
      _lastMeasure = null;
    });
    _toast(
        'Check span recorded (withheld from calibration) — '
        '${_scan.spans.where((s) => s.role == SpanRole.check).length} '
        'withheld so far.');
    try {
      await ScanStore.save(_scan);
    } catch (_) {
      // Simulated/unsaved: in-memory only is fine.
    }
  }

  /// Rename the scan. Persisted scans update in the store; unsaved (simulated)
  /// scans rename in memory only.
  Future<void> _rename() async {
    final controller = TextEditingController(text: _scan.name);
    final name = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Rename scan'),
        content: TextField(
          controller: controller,
          autofocus: true,
          maxLength: 60,
          onSubmitted: (v) => Navigator.of(context).pop(v),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(controller.text),
            child: const Text('Rename'),
          ),
        ],
      ),
    );
    if (name == null || name.trim().isEmpty || name.trim() == _scan.name) {
      return;
    }
    setState(() => _scan.name = name.trim());
    try {
      await ScanStore.rename(_scan.id, _scan.name);
    } catch (_) {
      // Unsaved (simulated) scan — in-memory rename is enough.
    }
  }

  /// Point-cloud extents, for cloud-only scans (mesh empty → dims were zeros).
  vm.Vector3 get _cloudDims =>
      _scan.pointCloud?.dimensions() ?? vm.Vector3.zero();

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: GestureDetector(
          onTap: _rename,
          child: Text(_scan.name),
        ),
        actions: [
          IconButton(
            onPressed: () => setState(() => _measure = !_measure),
            tooltip:
                _measure ? 'Exit measure mode' : 'Measure (tap two points)',
            color: _measure ? Theme.of(context).colorScheme.primary : null,
            icon: const Icon(Icons.square_foot),
          ),
          IconButton(
            onPressed: _busy ? null : _showExportSheet,
            icon: const Icon(Icons.ios_share),
            tooltip: 'Export / Share',
          ),
        ],
      ),
      body: LayoutBuilder(
        builder: (context, constraints) {
          return Column(
            children: [
              // 3D viewport — interactive software-rendered mesh (orbit/pan/zoom),
              // with a shade-mode selector overlaid top-right.
              Expanded(
                child: Stack(
                  children: [
                    Positioned.fill(
                      child: Container(
                        margin: const EdgeInsets.all(Insets.m),
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(16),
                          border: Border.all(
                            color: Theme.of(context)
                                .colorScheme
                                .onSurface
                                .withValues(alpha: 0.12),
                          ),
                        ),
                        child: MeshView(
                          scan: _scan,
                          mode: _mode,
                          measureMode: _measure,
                          onMeasured: (d) => setState(() => _lastMeasure = d),
                          planarCompletion: _planarCompletion,
                          completionObjects: _vectorObjects,
                        ),
                      ),
                    ),
                    Positioned(
                      top: Insets.l,
                      right: Insets.l,
                      child: _ModeSelector(
                        mode: _mode,
                        meshAvailable: !_scan.mesh.isEmpty,
                        onChanged: (m) => setState(() => _mode = m),
                      ),
                    ),
                    // Planar completion caption — always visible while the
                    // completion is on: what is inferred, that it is NOT scanned
                    // geometry, and the convex-hull limit (honest labelling).
                    if (_planarCompletion && _vectorObjects.isNotEmpty)
                      Positioned(
                        top: Insets.l,
                        left: Insets.l,
                        child: Container(
                          constraints: const BoxConstraints(maxWidth: 320),
                          padding: const EdgeInsets.symmetric(
                            horizontal: Insets.s,
                            vertical: Insets.xs,
                          ),
                          decoration: BoxDecoration(
                            color: Colors.black.withValues(alpha: 0.55),
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(
                              color: planarCompletionOutlineColor
                                  .withValues(alpha: 0.5),
                            ),
                          ),
                          child: const Text(
                            planarCompletionCaption,
                            style: TextStyle(
                              color: Colors.white70,
                              fontSize: 11,
                              height: 1.3,
                            ),
                          ),
                        ),
                      ),
                    // Reference-distance calibration (§6.3): with a measurement on
                    // screen whose true length you know, correct the scan's scale.
                    if (_measure && _lastMeasure != null)
                      Positioned(
                        left: Insets.l,
                        right: Insets.l,
                        bottom: Insets.m,
                        child: _CalibrationBar(
                          measured: _lastMeasure!,
                          calibrated: _scan.calibration,
                          onCalibrate: _calibrateScale,
                          onCheckSpan: _recordCheckSpan,
                        ),
                      ),
                  ],
                ),
              ),
              // Everything below the 3D view scrolls (capped at half the
              // body) instead of squeezing the viewport off a phone
              // screen: the view keeps a sensible minimum height and the
              // stats/lists/actions become reachable by scrolling.
              ConstrainedBox(
                constraints: BoxConstraints(
                  maxHeight: constraints.maxHeight * 0.5,
                ),
                child: SingleChildScrollView(child: _belowViewport()),
              ),
            ],
          );
        },
      ),
    );
  }

  /// Everything under the 3D viewport: stats, plane/vector lists, the AR
  /// button and the action bar. [build] wraps this in a capped scrollable
  /// so a tall stack scrolls instead of squeezing the viewport.
  Widget _belowViewport() {
    final m = _scan.mesh;
    final dims = m.dimensions();
    return Column(
      children: [
        // stats + honest quality label
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: Insets.m),
          child: Row(
            children: [
              _Stat(label: 'Quality', value: _scan.quality.label),
              // Cloud-only scans (Android before meshing) report points, and
              // Size comes from the cloud — an empty mesh would read zeros.
              if (_scan.mesh.isEmpty) ...[
                _Stat(
                  label: 'Points',
                  value: _fmt(_scan.pointCloud?.count ?? 0),
                ),
                _Stat(
                  label: 'Size',
                  value:
                      '${_cloudDims.x.toStringAsFixed(2)}×${_cloudDims.y.toStringAsFixed(2)}×${_cloudDims.z.toStringAsFixed(2)} m',
                ),
              ] else ...[
                _Stat(label: 'Triangles', value: _fmt(m.triangleCount)),
                _Stat(
                  label: 'Size',
                  value:
                      '${dims.x.toStringAsFixed(2)}×${dims.y.toStringAsFixed(2)}×${dims.z.toStringAsFixed(2)} m',
                ),
                if (_scan.planes.isNotEmpty)
                  _Stat(label: 'Planes', value: '${_scan.planes.length}'),
              ],
            ],
          ),
        ),
        const SizedBox(height: Insets.m),
        // Planar completion (viewer only): translucent surfaces over the
        // fitted plane objects, so the scan's gaps are visible. Enabled
        // only when planes were actually fitted; disabled with the honest
        // reason otherwise. The overlay is drawn — never saved into the
        // mesh, never exported.
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: Insets.m),
          // One compact line, not a two-line tile: the viewer's body is a
          // fixed column, and a taller control here pushes the sections
          // below it off the bottom of a short screen.
          child: Row(
            children: [
              Expanded(
                child: Text(
                  _vectorObjects.isEmpty
                      ? '$planarCompletionLabel — $planarCompletionNoPlanesReason'
                      : planarCompletionLabel,
                  style: const TextStyle(fontSize: 13),
                ),
              ),
              Switch(
                materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                value: _planarCompletion,
                onChanged: _vectorObjects.isEmpty
                    ? null
                    : (on) => setState(() => _planarCompletion = on),
              ),
            ],
          ),
        ),
        // Structural recognition layer: ARCore-tracked planes, persisted per
        // scan — walls/floors/ceilings with metric extents.
        if (_scan.planes.isNotEmpty) ...[
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: Insets.m),
            child: Theme(
              data: Theme.of(context)
                  .copyWith(dividerColor: Colors.transparent),
              child: ExpansionTile(
                tilePadding: EdgeInsets.zero,
                title: Text(
                  'Structural planes (${_scan.planes.length})',
                  style: const TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                subtitle: Text(
                  'ARCore-tracked surfaces — the civil-engineering layer',
                  style: TextStyle(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                    fontSize: 12,
                  ),
                ),
                children: [
                  for (final p in _scan.planes)
                    ListTile(
                      dense: true,
                      leading: Icon(
                        p.type == 'VERTICAL'
                            ? Icons.rectangle_outlined
                            : Icons.crop_square,
                        size: 20,
                        color: Theme.of(context).colorScheme.primary,
                      ),
                      title: Text(
                        '${p.surfaceKind} — ${p.extentX.toStringAsFixed(2)}×${p.extentZ.toStringAsFixed(2)} m',
                      ),
                      subtitle: Text(
                        'at y=${p.cy.toStringAsFixed(2)} m · ${p.polygonVertices}-pt outline',
                        style: TextStyle(
                          color:
                              Theme.of(context).colorScheme.onSurfaceVariant,
                          fontSize: 11,
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
          const SizedBox(height: Insets.m),
        ],
        // Vector objects (vectorizePlanes ON): the fitted planes with the
        // D2 road tag — the user marks a ground/unclassified plane as
        // "Road" (roads lie at ground level, so geometry alone cannot
        // separate them; no auto-classification until the ML phase).
        if (_vectorObjects.isNotEmpty) ...[
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: Insets.m),
            child: Theme(
              data: Theme.of(context)
                  .copyWith(dividerColor: Colors.transparent),
              child: ExpansionTile(
                tilePadding: EdgeInsets.zero,
                title: Text(
                  'Vector objects (${_vectorObjects.length})',
                  style: const TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                subtitle: Text(
                  'Fitted planes — tag a surface as road for the report '
                  'and exports',
                  style: TextStyle(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                    fontSize: 12,
                  ),
                ),
                children: [
                  for (var i = 0; i < _vectorObjects.length; i++)
                    ListTile(
                      dense: true,
                      leading: Icon(
                        _vectorObjects[i].cls == VectorClass.road
                            ? Icons.route
                            : Icons.rectangle_outlined,
                        size: 20,
                        color: Theme.of(context).colorScheme.primary,
                      ),
                      title: Text(
                        '${vectorClassLabel(_vectorObjects[i].cls)} — '
                        '${_fmt(_vectorObjects[i].inlierCount)} inliers · '
                        'fit residual '
                        '${_vectorObjects[i].rmsMm.toStringAsFixed(1)} mm',
                      ),
                      subtitle: Text(
                        // The standing marker rides on final objects only:
                        // provisional live fits are labelled provisional,
                        // not graded (planeStanding returns null for them).
                        [
                          _vectorObjects[i].provisional
                              ? 'provisional'
                              : 'final',
                          planeStandingMarker(_vectorObjects[i]),
                          '${(_vectorObjects[i].extentCovered.clamp(0.0, 1.0) * 100).round()}% extent',
                        ]
                            .whereType<String>()
                            .join(' · '),
                        style: TextStyle(
                          color:
                              Theme.of(context).colorScheme.onSurfaceVariant,
                          fontSize: 11,
                        ),
                      ),
                      trailing: canTagAsRoad(_vectorObjects[i])
                          ? TextButton(
                              onPressed:
                                  _busy ? null : () => _setRoadTag(i, true),
                              child: const Text('Tag as road'),
                            )
                          : (_vectorObjects[i].cls == VectorClass.road
                              ? TextButton(
                                  onPressed: _busy
                                      ? null
                                      : () => _setRoadTag(i, false),
                                  child: const Text('Remove road tag'),
                                )
                              : null),
                    ),
                ],
              ),
            ),
          ),
          const SizedBox(height: Insets.m),
        ],
        // De-drift banner — only when the scan looks duplicated (the "two
        // toilets" case). Honest: says what it found and what a fix would do.
        if (_drift.doubled)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: Insets.m),
            child: Container(
              padding: const EdgeInsets.all(Insets.s),
              decoration: BoxDecoration(
                border: Border.all(
                  color: Theme.of(context)
                      .colorScheme
                      .secondary
                      .withValues(alpha: 0.4),
                ),
                borderRadius: BorderRadius.circular(12),
              ),
              child: Row(
                children: [
                  Icon(
                    Icons.content_copy,
                    size: 18,
                    color: Theme.of(context).colorScheme.secondary,
                  ),
                  const SizedBox(width: Insets.s),
                  Expanded(
                    child: Text(
                      _drift.summary,
                      style: const TextStyle(fontSize: 12, height: 1.3),
                    ),
                  ),
                  const SizedBox(width: Insets.s),
                  TextButton(
                    onPressed: _busy ? null : _fixDoubling,
                    child: const Text('Merge'),
                  ),
                ],
              ),
            ),
          ),
        if (_drift.doubled) const SizedBox(height: Insets.m),
        // View in AR — place/walk the scan at real scale (iOS AR Quick Look).
        // Needs a triangulated mesh AND a device that can actually present
        // AR: [ArService.checkAvailability] decides (mesh / ARCore on
        // Android / AR Quick Look on iOS), and an unavailable AR greys the
        // button out with the honest reason instead of failing on tap.
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: Insets.m),
          child: Tooltip(
            message: switch (_arAvailability) {
              null => 'Checking AR availability…',
              ArAvailability.supported => 'Open in AR at real scale',
              final a => a.reason,
            },
            child: SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                onPressed: (_busy || !(_arAvailability?.supported ?? false))
                    ? null
                    : _viewInAR,
                icon: const Icon(Icons.view_in_ar),
                label: Text(
                  'View in AR — '
                  '${_arAvailability?.shortReason ?? 'real scale'}',
                  maxLines: 2,
                ),
              ),
            ),
          ),
        ),
        const SizedBox(height: Insets.m),
        // straighten + optimize controls — "Straighten walls" snaps the mesh
        // onto the tracked structural planes (Room scans with ≥3 planes in a
        // gravity-aligned frame; anything else is disabled with the honest
        // reason). It is reversible: the pre-straightening mesh is archived
        // (disk for saved scans, memory for this session) and the button
        // becomes "Undo straighten". Optimize cleans a triangulated mesh; a
        // points-only scan has nothing for either to do, so they're disabled
        // honestly.
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: Insets.m),
          child: Column(
            children: [
              Row(
                children: [
                  Expanded(
                    child: Tooltip(
                      message: _canUndoStraighten
                          ? 'Restore the mesh as it was before straightening'
                          : (_straightenReason ??
                              'Snap walls exactly vertical and square'),
                      child: OutlinedButton.icon(
                        onPressed: _straightenActionEnabled
                            ? (_canUndoStraighten
                                ? _undoStraighten
                                : _straighten)
                            : null,
                        icon: Icon(
                          _canUndoStraighten
                              ? Icons.undo
                              : Icons.architecture,
                        ),
                        label: Text(
                          _canUndoStraighten
                              ? 'Undo straighten'
                              : 'Straighten walls',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: Insets.s),
                  Expanded(
                    child: Tooltip(
                      message: _scan.mesh.isEmpty
                          ? 'Needs a mesh — points are already voxel-reduced'
                          : 'Weld, de-speckle, decimate',
                      child: OutlinedButton.icon(
                        onPressed:
                            (_busy || _scan.mesh.isEmpty) ? null : _autoClean,
                        icon: const Icon(Icons.auto_fix_high),
                        label: const Text('Optimize'),
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: Insets.s),
              SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  onPressed: _busy ? null : _showExportSheet,
                  icon: const Icon(Icons.share),
                  label: const Text('Export'),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: Insets.l),
      ],
    );
  }

  Future<void> _autoClean() async {
    setState(() => _busy = true);
    // Runs the same pipeline as the post-capture pass, on a background isolate
    // (ScanProcessor.reclean → compute()), so a big mesh never janks the UI.
    final cleaned =
        await ScanProcessor.reclean(_scan.mesh, triangleBudget: 150000);
    if (!mounted) return;
    setState(() {
      _scan.mesh = cleaned;
      // Points are the scan (CONTRACT v2 section 1): Optimize re-cleans only
      // the BY-PRODUCT mesh of a fused-voxels scan. The plugin's points are
      // the scan's geometry — they keep their arrays and their origin
      // statement, because the weld/decimate pass rewrites each mesh vertex
      // in place (non-rigid): there is no single transform to carry the
      // points through.
      if (_scan.pointCloudOrigin != PointCloudOrigin.fusedVoxels) {
        _scan.pointCloud = cloudFromMesh(cleaned);
        _scan.pointCloudOrigin = PointCloudOrigin.processedMesh;
      }
      _scan.processMetricsJson = null;
      _drift = DeDrift.analyze(cleaned);
      _busy = false;
    });
    _refreshArAvailability(); // mesh changed → AR availability may flip on
    _toast('Optimized to ${_fmt(cleaned.triangleCount)} triangles');
  }

  /// Merge drift-doubled geometry (the "two toilets" fix). Fuses the overlapping
  /// copies into one surface, then re-analyzes so the banner clears when resolved.
  Future<void> _fixDoubling() async {
    setState(() => _busy = true);
    final before = _scan.mesh.vertexCount;
    final merged = DeDrift.merge(_scan.mesh);
    if (!mounted) return;
    setState(() {
      _scan.mesh = merged;
      // Points are the scan (CONTRACT v2 section 1): the merge fuses the
      // by-product mesh's doubled surfaces only — a fused-voxels scan's
      // plugin points keep their arrays and their origin statement (the
      // dedrift merge is per-vertex, non-rigid: no transform to apply).
      if (_scan.pointCloudOrigin != PointCloudOrigin.fusedVoxels) {
        _scan.pointCloud = cloudFromMesh(merged);
        _scan.pointCloudOrigin = PointCloudOrigin.processedMesh;
      }
      _scan.processMetricsJson = null;
      _drift = DeDrift.analyze(merged);
      _busy = false;
    });
    _refreshArAvailability(); // mesh changed → AR availability may flip on
    _toast(
      'Merged duplicates: ${_fmt(before)} → ${_fmt(merged.vertexCount)} vertices',
    );
  }

  /// Why "Straighten walls" is disabled, or null when the scan qualifies
  /// (the same policy [straightenRoom] enforces — the button and the action
  /// cannot disagree).
  String? get _straightenReason => straightenDisabledReason(_scan);

  /// The first action slot is enabled while not busy: Undo when a backup
  /// exists (session or disk), otherwise Straighten — and Straighten only
  /// when the scan qualifies.
  bool get _straightenActionEnabled =>
      !_busy && (_canUndoStraighten || _straightenReason == null);

  /// "Straighten walls": snap the mesh onto its straightened structural
  /// planes, make the result reversible (archive the pre-straightening state
  /// BEFORE the saved scan is replaced), re-save, and report the measured
  /// outcome in one line.
  Future<void> _straighten() async {
    final reason = _straightenReason;
    if (reason != null) return; // disabled buttons don't reach here anyway
    setState(() => _busy = true);
    // One frame for the busy state to paint before the straightening pass
    // (pure Dart, main isolate: a few hundred ms on a large room mesh).
    await Future<void>.delayed(Duration.zero);
    if (!mounted) return;

    // The state Undo must restore — captured BEFORE anything is replaced.
    // The cloud rides along ONLY for a fused-voxels scan with points (the
    // straighten snaps those points, so undo must give them back); holding
    // the old instance is safe — the pass builds its result as a copy
    // (copyWith at straighten.dart:122 into a fresh positions array), it
    // never mutates the old cloud in place. Every other origin re-derives
    // its cloud from the restored mesh, so there is nothing to hold.
    final cloud = _scan.pointCloud;
    final backup = StraightenBackup(
      mesh: _scan.mesh,
      planes: List.of(_scan.planes),
      processMetricsJson: _scan.processMetricsJson,
      cloud: (_scan.pointCloudOrigin == PointCloudOrigin.fusedVoxels &&
              cloud != null &&
              !cloud.isEmpty)
          ? cloud
          : null,
    );
    final result = straightenRoom(_scan, RegularizeOptions());
    final metrics = straightenMetricsOf(result);
    if (metrics == null) {
      setState(() => _busy = false);
      return; // not qualified after all — nothing changed
    }

    // Archive the pre-straightening mesh in the scan directory BEFORE the
    // re-save replaces mesh.stm1 — the reversible half of the action.
    try {
      await ScanStore.saveStraightenBackup(
        _scan,
        planes: backup.planes,
        processMetricsJson: backup.processMetricsJson,
      );
    } catch (_) {
      // Unsaved/undirectory'd scan: the in-memory backup still allows undo.
    }

    if (!mounted) return;
    setState(() {
      _preStraighten = backup;
      _scan.mesh = result.mesh;
      _scan.planes = List.of(result.planes);
      _scan.pointCloud = result.pointCloud;
      // The straighten's own statement, not a blanket processedMesh: a
      // fused-voxels scan's plugin points follow the snap (the pass hands
      // them through the same per-vertex rule — straighten.dart:112,122),
      // and the undo restores them from the backup; every other scan
      // re-derives its cloud from the straightened mesh — processedMesh.
      _scan.pointCloudOrigin = result.pointCloudOrigin;
      _scan.processMetricsJson = result.processMetricsJson;
      _drift = DeDrift.analyze(result.mesh);
      _busy = false;
    });
    _refreshArAvailability(); // mesh changed → AR availability may flip on
    _refreshStraightenBackup();
    // Re-save so the stored scan is the straightened one (processing
    // replaces the saved scan — same contract as Optimize).
    try {
      await ScanStore.save(_scan);
    } catch (_) {
      // Simulated/unsaved: in-memory only is fine.
    }
    _toast(
      'Straightened ${metrics.movedVertices} points, '
      'max shift ${(metrics.maxDisplacementMeters * 100).toStringAsFixed(1)} cm',
    );
  }

  /// "Undo straighten": restore the archived pre-straightening mesh, planes
  /// and processing metrics — from this session's memory, or from the scan
  /// directory when the straighten happened in an earlier session.
  Future<void> _undoStraighten() async {
    var backup = _preStraighten;
    if (backup == null) {
      try {
        backup = await ScanStore.loadStraightenBackup(_scan.id);
      } catch (_) {
        backup = null;
      }
    }
    if (backup == null || backup.mesh.isEmpty) {
      _toast('No straighten backup found');
      return;
    }
    setState(() => _busy = true);
    await Future<void>.delayed(Duration.zero);
    if (!mounted) return;
    final restored = backup;
    setState(() {
      _scan.mesh = restored.mesh;
      if (restored.planes.isNotEmpty) {
        _scan.planes = List.of(restored.planes);
      }
      // Points are the scan (CONTRACT v2 section 1): since E-2 the
      // straighten snaps a fused-voxels scan's plugin points, so the undo
      // restores them from the backup — positions exactly as they were,
      // colours, confidence, sample count and class with them; the origin
      // stays fusedVoxels. A backup of an older version holds no cloud
      // (that version's pass had not touched the points), so the cloud
      // stays exactly as it is. A scan of any other origin re-derives its
      // cloud from the restored mesh — processedMesh, as before.
      if (_scan.pointCloudOrigin == PointCloudOrigin.fusedVoxels) {
        if (restored.cloud != null) {
          _scan.pointCloud = restored.cloud;
        }
      } else {
        _scan.pointCloud = cloudFromMesh(restored.mesh);
        _scan.pointCloudOrigin = PointCloudOrigin.processedMesh;
      }
      _scan.processMetricsJson = restored.processMetricsJson;
      _drift = DeDrift.analyze(restored.mesh);
      _preStraighten = null;
      _busy = false;
    });
    _refreshArAvailability();
    try {
      await ScanStore.deleteStraightenBackup(_scan.id);
      await ScanStore.save(_scan);
    } catch (_) {
      // Simulated/unsaved: in-memory restore is the whole story.
    }
    _refreshStraightenBackup();
    _toast('Straighten undone — original mesh restored');
  }

  /// Place/walk the scan at real scale via AR Quick Look. Honest failure messages
  /// (no AR support, USDZ export failed) rather than a silent no-op.
  Future<void> _viewInAR() async {
    setState(() => _busy = true);
    try {
      if (!await _ar.isSupported()) {
        _toast('AR isn’t available on this device');
        return;
      }
      await _ar.viewInAR(_scan);
    } on ArException catch (e) {
      _toast(e.message);
    } on MissingPluginException {
      _toast('AR viewing isn’t available in this build');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _showExportSheet() {
    final cloudOnly = _scan.mesh.isEmpty;
    final theme = Theme.of(context);
    showModalBottomSheet<void>(
      context: context,
      // Theme surface, so the sheet stays readable in both themes.
      backgroundColor: theme.bottomSheetTheme.modalBackgroundColor ??
          theme.colorScheme.surface,
      // Ten rows now (8 formats + the splat seed + Photos, on a scan with
      // points) — let the sheet grow past the default 9/16 cap and scroll
      // instead of overflowing.
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) {
        final sheetTheme = Theme.of(ctx);
        return SafeArea(
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const SizedBox(height: Insets.s),
                const Text(
                  'Export to…',
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                if (cloudOnly) ...[
                  const SizedBox(height: Insets.s),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: Insets.m),
                    child: Text(
                      'Points-only scan — mesh formats (STL/GLB/glTF/USDZ) need '
                      'triangulation, which is queued. PLY opens in MeshLab / '
                      'CloudCompare; OBJ exports vertices without faces.',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        color: sheetTheme.colorScheme.onSurfaceVariant,
                        fontSize: 12,
                      ),
                    ),
                  ),
                ],
                const SizedBox(height: Insets.s),
                for (final f in ExportService.offered)
                  _exportOption(f, sheetTheme, ctx),
                _seedExportOption(sheetTheme, ctx),
                const Divider(height: 1),
                ListTile(
                  leading: const Icon(Icons.photo_library_outlined),
                  title: const Text('Save render to Photos'),
                  subtitle: const Text('Saves a snapshot of the 3D view'),
                  onTap: () {
                    Navigator.pop(ctx);
                    _saveToPhotos();
                  },
                ),
                const SizedBox(height: Insets.s),
              ],
            ),
          ),
        );
      },
    );
  }

  /// One row of the export sheet: greyed out — with the honest reason as its
  /// subtitle — when this scan can't produce the format ([ExportService
  /// .disabledReason]), tappable otherwise.
  Widget _exportOption(ExportFormat f, ThemeData theme, BuildContext sheetCtx) {
    final reason = ExportService.disabledReason(_scan, f);
    final disabled = reason != null;
    final greyed = theme.colorScheme.onSurface.withValues(alpha: 0.38);
    // The plane deliverables' summary line (R20): how many planes are written
    // and how many were left out as doubtful — e.g. "DXF: 6 firm planes; 9
    // doubtful planes not exported". The PTS cloud format gets its own
    // summary: the point count and the cloud's stated origin.
    final summary = ExportService.planeExportSummary(_scan, f) ??
        ExportService.ptsExportSummary(_scan, f);
    return ListTile(
      enabled: !disabled,
      leading: Icon(
        Icons.description_outlined,
        color: disabled ? greyed : null,
      ),
      title: Text(
        f.label,
        style: TextStyle(color: disabled ? greyed : null),
      ),
      subtitle: disabled
          ? Text(reason, style: const TextStyle(fontSize: 11))
          : summary == null
              ? null
              : Text(summary, style: const TextStyle(fontSize: 11)),
      trailing: const Icon(Icons.chevron_right),
      onTap: disabled
          ? null
          : () {
              Navigator.pop(sheetCtx);
              _doExport(f);
            },
    );
  }

  /// The Gaussian splat seed row. Unlike the format rows, its sub-text is
  /// ALWAYS the honest explanation of what the file is (the captured point
  /// set in the splat format — not a trained splat, it needs training on a
  /// computer); when the scan has no points the row greys out and the
  /// sub-text becomes the reason, exactly like the other rows.
  Widget _seedExportOption(ThemeData theme, BuildContext sheetCtx) {
    final reason = ExportService.seedDisabledReason(_scan);
    final disabled = reason != null;
    final greyed = theme.colorScheme.onSurface.withValues(alpha: 0.38);
    return ListTile(
      enabled: !disabled,
      leading: Icon(
        Icons.grain,
        color: disabled ? greyed : null,
      ),
      title: Text(
        ExportService.seedLabel,
        style: TextStyle(color: disabled ? greyed : null),
      ),
      subtitle: Text(
        reason ?? ExportService.seedSubtitle,
        style: const TextStyle(fontSize: 11),
      ),
      trailing: const Icon(Icons.chevron_right),
      onTap: disabled
          ? null
          : () {
              Navigator.pop(sheetCtx);
              _shareSeed();
            },
    );
  }

  /// Share the untrained Gaussian splat seed via the system share sheet —
  /// the same local-file path as the other formats (no network, no Photos).
  Future<void> _shareSeed() async {
    setState(() => _busy = true);
    try {
      await _export.shareSeedPly(_scan);
    } catch (e) {
      _toast('Export failed: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _doExport(ExportFormat f) async {
    // Location is opt-in for exports, exactly like the PDF report and the
    // review bundle: for the two formats that can carry the scan's GPS
    // position (E57 coordinateMetadata, the IFC IfcSite) a geotagged scan is
    // asked FIRST — a dismissal exports nothing.
    var includeLocation = false;
    if (_scan.geo != null && formatCarriesLocation(f)) {
      final choice = await _askExportIncludeLocation(f);
      if (choice == null || !mounted) return; // dismissed: nothing exported
      includeLocation = choice;
    }
    // Doubtful planes are opt-in too (R20): the CAD/BIM plane deliverables
    // write only firm planes by default — a scan that HAS doubtful fitted
    // planes is asked in the same place and style; a dismissal exports
    // nothing.
    var includeDoubtful = false;
    if (formatCarriesPlaneStanding(f) && ExportService.hasDoubtfulPlanes(_scan)) {
      final choice = await _askExportIncludeDoubtfulPlanes(f);
      if (choice == null || !mounted) return; // dismissed: nothing exported
      includeDoubtful = choice;
    }
    setState(() => _busy = true);
    try {
      await _export.shareToTools(
        _scan,
        f,
        includeLocation: includeLocation,
        includeDoubtful: includeDoubtful,
      );
    } catch (e) {
      _toast('Export failed: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<bool?> _askExportIncludeLocation(ExportFormat f) =>
      askExportIncludeLocation(context, f);

  Future<bool?> _askExportIncludeDoubtfulPlanes(ExportFormat f) =>
      askExportIncludeDoubtfulPlanes(context, f);

  Future<void> _saveToPhotos() async {
    setState(() => _busy = true);
    try {
      final png = await renderScanToPng(_scan);
      await _export.saveRenderToPhotos(png);
      _toast('Saved render to Photos');
    } catch (e) {
      _toast('Save failed: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _toast(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  static String _fmt(int n) =>
      n >= 1000 ? '${(n / 1000).toStringAsFixed(1)}k' : '$n';
}

class _Stat extends StatelessWidget {
  const _Stat({required this.label, required this.value});
  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    return Expanded(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: TextStyle(
              color: Theme.of(context).colorScheme.onSurfaceVariant,
              fontSize: 12,
            ),
          ),
          const SizedBox(height: 2),
          Text(
            value,
            style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
          ),
        ],
      ),
    );
  }
}

/// A compact vertical toggle for the four shade modes, floated over the viewport.
class _ModeSelector extends StatelessWidget {
  const _ModeSelector({
    required this.mode,
    required this.onChanged,
    this.meshAvailable = true,
  });
  final ShadeMode mode;
  final ValueChanged<ShadeMode> onChanged;

  /// False for cloud-only scans: solid/wire/heatmap shade triangles, which a
  /// points-only scan doesn't have — those modes render identically to Points,
  /// so they're disabled instead of pretending to work.
  final bool meshAvailable;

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
                  : m.label,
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

/// The measure-mode affordance for reference-distance calibration: shows the
/// measured span and offers to correct the scan's scale against a known true
/// length. Also shows the existing calibration, when one is set.
class _CalibrationBar extends StatelessWidget {
  const _CalibrationBar({
    required this.measured,
    required this.calibrated,
    required this.onCalibrate,
    required this.onCheckSpan,
  });

  final double measured;
  final ScanCalibration? calibrated;
  final void Function(double measured) onCalibrate;

  /// Records the measured span as a withheld CHECK span — measurement only,
  /// no calibration, no geometry change (plan I03).
  final void Function(double measured) onCheckSpan;

  @override
  Widget build(BuildContext context) {
    return Card(
      color: const Color(0xCC14171F),
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: Insets.m,
          vertical: Insets.s,
        ),
        child: Row(
          children: [
            const Icon(Icons.straighten, color: Color(0xFFFFB454), size: 20),
            const SizedBox(width: Insets.s),
            Expanded(
              child: Text(
                calibrated == null
                    ? 'Measured ${measured.toStringAsFixed(3)} m — true length known?'
                    : 'Calibrated ×${calibrated!.factor.toStringAsFixed(4)} '
                        '(${calibrated!.summary})',
                style: const TextStyle(fontSize: 14, color: Colors.white70),
              ),
            ),
            const SizedBox(width: Insets.s),
            TextButton(
              style: TextButton.styleFrom(minimumSize: const Size(64, 44)),
              onPressed: () => onCalibrate(measured),
              child: const Text('Set reference…'),
            ),
            TextButton(
              style: TextButton.styleFrom(minimumSize: const Size(64, 44)),
              onPressed: () => onCheckSpan(measured),
              child: const Text('Check span…'),
            ),
          ],
        ),
      ),
    );
  }
}
