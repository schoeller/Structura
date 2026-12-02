import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart'
    show AndroidViewSurfaceController, PlatformViewHitTestBehavior;
import 'package:flutter/services.dart';
import 'package:geolocator/geolocator.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';

import '../capture/capture_channel.dart';
import '../mesh/scan_processor.dart';
import '../model/scan.dart';
import '../storage/scan_store.dart';
import 'theme.dart';
import 'viewer_screen.dart';

/// The capture session state machine. Legal transitions:
///
///   preparing → choosing → scanning → (finishing flag) → done/navigation
///   scanning → cancelled → exited (cancel)
///   scanning → typed failure → choosing  (CLEAN RESTART: the native side
///       closes ARCore during every finalization, so a failed finish has ended
///       the session — the UI must never claim it is still live; the user
///       re-selects and starts a fresh scan generation)
///
/// Backgrounding while scanning cancels the session (exactly once, via the
/// `didChangeAppLifecycleState` observer below).
enum _CapturePhase { preparing, choosing, scanning }

/// Live capture. Shows the camera + depth-mesh overlay (rendered by the native
/// AR view behind this Flutter chrome), a coverage ring, and start/stop.
///
/// The native side owns the AR camera surface (a platform view); this screen is
/// the HUD over it plus the session controls.
class CaptureScreen extends StatefulWidget {
  const CaptureScreen({super.key});

  @override
  State<CaptureScreen> createState() => _CaptureScreenState();
}

class _CaptureScreenState extends State<CaptureScreen>
    with WidgetsBindingObserver {
  final _channel = CaptureChannel.instance;
  StreamSubscription<CaptureEvent>? _sub;
  double _coverage = 0;
  int _vertexCount = 0;
  String? _status;
  String? _appliedConfig;
  String? _counters;

  /// The phases BEFORE any depth frame is captured. Room vs Object is an
  /// explicit choice the user makes on a panel — capture never starts on a
  /// default preset — and frame recording is opt-in right there.
  _CapturePhase _phase = _CapturePhase.preparing;
  CaptureMode _mode = CaptureMode.room;
  bool _record = false;

  /// Loop-closure seam offset (metres) once the walk returned to its start —
  /// shown in the HUD and shipped with the scan metadata.
  double? _loopDrift;
  bool _scanning = false;
  bool _finishing = false;
  ProcessStage? _processStage;
  ProcessMetrics? _processMetrics;
  ScanGeo? _scanGeo;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _prepare();
  }

  /// Backgrounding during a scan terminates the session exactly once — an
  /// ARCore session that survives the activity losing visibility produces
  /// pose-discontinuous frames that would silently corrupt the fused field.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      if (_phase == _CapturePhase.scanning && !_finishing) {
        _cancel();
      }
    }
  }

  /// Camera permission only — capture STARTS on the user's explicit tap.
  Future<void> _prepare() async {
    final status = await Permission.camera.request();
    if (!status.isGranted) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Camera permission is required to scan.')),
      );
      Navigator.of(context).pop();
      return;
    }
    if (mounted) setState(() => _phase = _CapturePhase.choosing);
  }

  Future<void> _startCapture() async {
    setState(() => _phase = _CapturePhase.preparing);
    // Opt-in geotag: position + compass at session start give the full
    // ARCore-world → East-North-Up alignment (see ScanGeo). Never blocks,
    // never fails a scan.
    _scanGeo = await _fetchGeo();
    String? recordDir;
    if (_record) {
      try {
        final docs = await getApplicationDocumentsDirectory();
        recordDir = p.join(
          docs.path,
          'recordings',
          DateTime.now().microsecondsSinceEpoch.toString(),
        );
      } catch (_) {
        recordDir = null; // recording silently unavailable — capture unaffected
      }
    }
    await _channel.start(
      mode: _mode,
      record: _record && recordDir != null,
      recordDir: recordDir,
    );
    _sub = _channel.events().listen((e) {
      if (!mounted) return;
      setState(() {
        _coverage = e.coverage;
        _vertexCount = e.vertexCount;
        if (e.status != null) _status = e.status;
        if (e.appliedConfig != null) _appliedConfig = e.appliedConfig;
        if (e.loopClosed) _loopDrift = e.driftMeters;
        // live acquisition counters — drops and failures are visible, not hidden
        if (e.acquired != null) {
          // Throughput line: where the frame budget goes. Depth arriving
          // slowly (interval) is the device/ARCore; acquire/copy/integrate/
          // record approaching the interval is our processing bound.
          final interval = e.depthIntervalMs ?? 0;
          final timing = <String>[
            if (interval > 0) 'depth every ${interval.toStringAsFixed(0)}ms',
            if ((e.acquireMs ?? 0) > 0) 'acquire ${(e.acquireMs!).toStringAsFixed(1)}',
            if ((e.copyMs ?? 0) > 0) 'copy ${(e.copyMs!).toStringAsFixed(1)}',
            if (e.frameMsAvg > 0) 'fuse ${e.frameMsAvg.toStringAsFixed(1)}',
            if ((e.recordMs ?? 0) > 0) 'record ${(e.recordMs!).toStringAsFixed(1)}',
          ];
          _counters = 'acquired ${e.acquired} · integrated ${e.integrated ?? 0}'
              '${(e.droppedQueueFull ?? 0) + (e.droppedNoBuffer ?? 0) > 0 ? ' · dropped ${(e.droppedQueueFull ?? 0) + (e.droppedNoBuffer ?? 0)}' : ''}'
              '${(e.failedFrames ?? 0) > 0 ? ' · failed ${e.failedFrames}' : ''}'
              '${timing.isEmpty ? '' : '\n${timing.join(' · ')} ms'}';
        }
      });
      // Loop closure is a one-shot, worth saying out loud: the seam offset is
      // MEASURED and recorded with the scan metadata. Automatic de-drift is
      // OFF by default (no measured registration improvement yet), so the
      // honest claim is: you can review and fuse it from the viewer.
      if (e.loopClosed && e.driftMeters != null && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              'Loop closed — the start seam is off by '
              '${(e.driftMeters! * 100).toStringAsFixed(0)} cm '
              '(recorded with the scan; you can fuse it from the viewer).',
            ),
          ),
        );
      }
    });
    setState(() {
      _scanning = true;
      _phase = _CapturePhase.scanning;
    });
  }

  /// Position + heading for the geotag, only when the user opted in. Any
  /// failure (permission, GPS off, timeout) degrades to an untagged scan.
  Future<ScanGeo?> _fetchGeo() async {
    try {
      if (!await ScanStore.geotagEnabled()) return null;
      final loc = await Permission.locationWhenInUse.request();
      if (!loc.isGranted) return null;
      if (!await Geolocator.isLocationServiceEnabled()) return null;
      final pos = await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.medium,
          timeLimit: Duration(seconds: 10),
        ),
      );
      final heading = ((pos.heading % 360) + 360) % 360;
      return ScanGeo(
        latitude: pos.latitude,
        longitude: pos.longitude,
        altitude: pos.altitude,
        horizontalAccuracy: pos.accuracy,
        verticalAccuracy: pos.altitudeAccuracy,
        headingDegrees: heading,
        // ARCore -Z ≈ initial facing (bearing `heading`); +X is 90° clockwise
        // from it, so its bearing from East equals the heading itself.
        worldYawOffsetDegrees: heading,
        capturedAt: DateTime.now(),
      );
    } catch (_) {
      return null;
    }
  }

  Future<void> _finish() async {
    setState(() => _finishing = true);
    await _sub?.cancel();
    try {
      // 1. Native fuses + returns the RAW scan (and its exact wire blobs).
      final raw = await _channel.finish();
      // 2. Process it — the step that was missing. Raw depth fusion is dense and
      //    noisy; ScanProcessor welds, de-speckles, decimates, and rebuilds
      //    normals on a background isolate before the viewer sees it. Quality-tuned.
      //    Automatic de-drift merging stays OFF (measured, reported — the viewer
      //    banner is the explicit path until a merge is proven to help).
      final scan = await ScanProcessor.process(
        raw.scan,
        onStage: (stage) {
          if (mounted) setState(() => _processStage = stage);
        },
        onMetrics: (metrics) {
          if (mounted) _processMetrics = metrics;
        },
        onDrift: (factor, merged) {
          // De-drift analysis is honest: report the measured duplication even
          // though automatic merging is off — the viewer offers the fix.
          if (mounted && !merged && factor >= 1.4) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text(
                  'Drift doubling detected (${factor.toStringAsFixed(1)}× overlap) — '
                  'you can fuse the copies from the viewer.',
                ),
              ),
            );
          }
        },
      );
      // Auto-save: a finished scan is never lost to a forgotten tap. Assign
      // the geotag (if any), persist — WITH the raw artifacts for comparison —
      // and surface failures without blocking. Simulated scans stay unsaved.
      scan.geo = _scanGeo;
      final m = _processMetrics;
      if (m != null) {
        scan.processMetricsJson = json.encode({
          'verticesBefore': m.verticesBefore,
          'trianglesBefore': m.trianglesBefore,
          'verticesAfter': m.verticesAfter,
          'trianglesAfter': m.trianglesAfter,
          'weldMerged': m.weldMerged,
          'islandTrianglesDropped': m.islandTrianglesDropped,
          'decimated': m.decimated,
          'componentsBefore': m.componentsBefore,
          'componentsAfter': m.componentsAfter,
        });
      }
      if (!_channel.simulate) {
        try {
          await ScanStore.save(
            scan,
            rawMeshBlob: raw.rawMeshBlob,
            rawCloudBlob: raw.rawCloudBlob,
          );
        } catch (e) {
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(content: Text('Scan could not be saved: $e')),
            );
          }
        }
      }
      if (!mounted) return;
      Navigator.of(context).pushReplacement(
        MaterialPageRoute(builder: (_) => ViewerScreen(scan: scan)),
      );
    } on CaptureFailure catch (f) {
      // Typed native outcome: the native side has ALREADY closed ARCore
      // (every finalization tears the session down), so the honest response
      // is a CLEAN RESTART — back to the pre-capture chooser with the
      // specific explanation, never a "still scanning" lie over a dead
      // session. The next start is a fresh scan generation.
      if (!mounted) return;
      setState(() {
        _finishing = false;
        _processStage = null;
        _scanning = false;
        _phase = _CapturePhase.choosing;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('${f.explanation} The session has ended — '
              'start a new scan when ready.'),
        ),
      );
    } catch (e) {
      // Native finalization has already torn down ARCore. A Dart timeout or a
      // decode/process error must not leave a scanning UI over that dead session.
      if (!mounted) return;
      setState(() {
        _finishing = false;
        _processStage = null;
        _scanning = false;
        _phase = _CapturePhase.choosing;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Could not finish the scan: $e')),
      );
    }
  }

  Future<void> _cancel() async {
    await _sub?.cancel();
    await _channel.cancel();
    if (mounted) Navigator.of(context).pop();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _sub?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        children: [
          // The native AR camera + live depth overlay renders here (Android).
          // Elsewhere (simulator / desktop) the honest placeholder stays, since
          // capture needs a real ARCore device anyway.
          Positioned.fill(child: _ArSurface()),

          // top bar
          SafeArea(
            child: Padding(
              padding: const EdgeInsets.all(Insets.m),
              child: Row(
                children: [
                  IconButton.filledTonal(
                    onPressed: _finishing ? null : _cancel,
                    icon: const Icon(Icons.close),
                  ),
                  const Spacer(),
                  // Capture mode label — the choice itself happens BEFORE
                  // capture starts, on the pre-capture panel.
                  Text(
                    _mode == CaptureMode.object ? 'OBJECT' : 'ROOM',
                    style: const TextStyle(
                        color: Colors.white70,
                        fontSize: 12,
                        letterSpacing: 1.2,
                        fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(width: Insets.s),
                  _CoverageChip(coverage: _coverage, verts: _vertexCount),
                ],
              ),
            ),
          ),

          // pre-capture chooser: Room vs Object is EXPLICIT, frame recording
          // is opt-in, and capture starts only on the user's tap.
          if (_phase == _CapturePhase.choosing)
            SafeArea(
              child: Align(
                alignment: Alignment.bottomCenter,
                child: Padding(
                  padding: const EdgeInsets.only(bottom: Insets.l),
                  child: _ModeChooser(
                    mode: _mode,
                    record: _record,
                    onMode: (m) => setState(() => _mode = m),
                    onRecord: (r) => setState(() => _record = r),
                    onStart: _startCapture,
                  ),
                ),
              ),
            ),

          // bottom controls (only once the session is live)
          if (_phase == _CapturePhase.scanning)
            SafeArea(
              child: Align(
                alignment: Alignment.bottomCenter,
                child: Padding(
                  padding: const EdgeInsets.only(bottom: Insets.l),
                  child: _finishing
                      ? _FinishingIndicator(stage: _processStage)
                      : _CaptureButton(
                          scanning: _scanning,
                          status: _status,
                          appliedConfig: _appliedConfig,
                          counters: _counters,
                          loopDrift: _loopDrift,
                          onFinish: _finish,
                        ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _ModeChooser extends StatelessWidget {
  const _ModeChooser({
    required this.mode,
    required this.record,
    required this.onMode,
    required this.onRecord,
    required this.onStart,
  });

  final CaptureMode mode;
  final bool record;
  final void Function(CaptureMode) onMode;
  final void Function(bool) onRecord;
  final VoidCallback onStart;

  @override
  Widget build(BuildContext context) {
    return Card(
      color: const Color(0xF00A0C10),
      child: Padding(
        padding: const EdgeInsets.all(Insets.l),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text(
              'What are you scanning?',
              textAlign: TextAlign.center,
              style: TextStyle(
                color: Colors.white,
                fontSize: 16,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: Insets.m),
            SegmentedButton<CaptureMode>(
              segments: const [
                ButtonSegment(
                  value: CaptureMode.room,
                  label: Text('Room'),
                  icon: Icon(Icons.meeting_room_outlined),
                ),
                ButtonSegment(
                  value: CaptureMode.object,
                  label: Text('Object'),
                  icon: Icon(Icons.category_outlined),
                ),
              ],
              selected: {mode},
              onSelectionChanged: (s) => onMode(s.first),
            ),
            const SizedBox(height: Insets.xs),
            Text(
              mode == CaptureMode.room
                  ? 'Walls, floors, corners · 30 mm voxels · up to 12 m. Walk the space slowly.'
                  : 'Small objects · 5 mm voxels · up to 2.5 m. Circle the object at ~0.5 m.',
              textAlign: TextAlign.center,
              style: const TextStyle(color: Colors.white60, fontSize: 12),
            ),
            const SizedBox(height: Insets.s),
            SwitchListTile(
              value: record,
              onChanged: onRecord,
              dense: true,
              contentPadding: EdgeInsets.zero,
              title: const Text('Record frames for diagnostics',
                  style: TextStyle(color: Colors.white70, fontSize: 13)),
              subtitle: const Text(
                  'Opt-in. Saves the exact frames the fusion integrates, so a '
                  'bad scan can be replayed and analyzed offline.',
                  style: TextStyle(color: Colors.white38, fontSize: 11)),
            ),
            const SizedBox(height: Insets.m),
            FilledButton.icon(
              onPressed: onStart,
              icon: const Icon(Icons.view_in_ar_outlined),
              label: const Text('Start scanning'),
            ),
          ],
        ),
      ),
    );
  }
}

class _CoverageChip extends StatelessWidget {
  const _CoverageChip({required this.coverage, required this.verts});
  final double coverage;
  final int verts;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      decoration: BoxDecoration(
        color: Colors.black.withOpacity(0.55),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(
            width: 18,
            height: 18,
            child: CircularProgressIndicator(
              value: coverage.clamp(0, 1),
              strokeWidth: 2.5,
              backgroundColor: Colors.white24,
            ),
          ),
          const SizedBox(width: 10),
          Text('${(coverage * 100).round()}%  ·  ${_fmt(verts)} pts',
              style: const TextStyle(fontSize: 13, color: Colors.white)),
        ],
      ),
    );
  }

  static String _fmt(int n) =>
      n >= 1000 ? '${(n / 1000).toStringAsFixed(1)}k' : '$n';
}

class _CaptureButton extends StatelessWidget {
  const _CaptureButton({
    required this.scanning,
    required this.onFinish,
    this.status,
    this.appliedConfig,
    this.counters,
    this.loopDrift,
  });
  final bool scanning;
  final VoidCallback onFinish;

  /// Native capture state (AR session / tracking / depth), from the plugin.
  /// Shown so the camera area is never a black box — if depth or tracking
  /// stalls, this says why.
  final String? status;

  /// The native values ACTUALLY applied at start (mode/voxel/depth/record).
  final String? appliedConfig;

  /// Live acquisition counters (acquired · integrated · dropped · failed).
  final String? counters;

  /// Loop-closure seam offset (metres) once the walk returned to start.
  final double? loopDrift;

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (appliedConfig != null) ...[
          Text(appliedConfig!,
              textAlign: TextAlign.center,
              style: const TextStyle(color: Color(0xFF4CC2FF), fontSize: 12)),
          const SizedBox(height: Insets.xs),
        ],
        if (status != null) ...[
          Text(status!,
              textAlign: TextAlign.center,
              style: const TextStyle(color: Color(0xFFFFB454), fontSize: 12)),
          const SizedBox(height: Insets.xs),
        ],
        if (counters != null) ...[
          Text(counters!,
              textAlign: TextAlign.center,
              style: const TextStyle(color: Colors.white38, fontSize: 11)),
          const SizedBox(height: Insets.xs),
        ],
        if (loopDrift != null) ...[
          Text(
            'Loop closed · seam ≈ ${(loopDrift! * 100).toStringAsFixed(0)} cm',
            textAlign: TextAlign.center,
            style: const TextStyle(color: Color(0xFF33CC88), fontSize: 12),
          ),
          const SizedBox(height: Insets.xs),
        ],
        Text(
          scanning ? 'Move slowly to cover every surface' : 'Starting…',
          style: const TextStyle(color: Colors.white70, fontSize: 13),
        ),
        const SizedBox(height: Insets.s),
        GestureDetector(
          onTap: scanning ? onFinish : null,
          child: Container(
            width: 74,
            height: 74,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: Colors.white,
              border: Border.all(color: const Color(0xFF4CC2FF), width: 4),
            ),
            child: const Icon(Icons.check, size: 34, color: Colors.black),
          ),
        ),
      ],
    );
  }
}

class _FinishingIndicator extends StatelessWidget {
  const _FinishingIndicator({this.stage});

  /// The current processing stage, once native has handed back the raw scan.
  /// Null while the native fuse is still running (before processing starts).
  final ProcessStage? stage;

  @override
  Widget build(BuildContext context) {
    final label = stage?.label ?? 'Reconstructing mesh…';
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        const CircularProgressIndicator(),
        const SizedBox(height: Insets.s),
        Text(label, style: const TextStyle(color: Colors.white70)),
      ],
    );
  }
}

/// The native capture surface. On Android this hosts the ARCore GL view
/// (`structura/ar_view` platform view — camera background + depth PiP + the
/// fusion feed). GLSurfaceView is a SurfaceView, so it MUST use hybrid
/// composition (`initExpensiveAndroidView`): the default virtual-display
/// embedding can't host SurfaceView rendering. Elsewhere, the honest
/// placeholder: capture needs a real device with a depth API regardless.
class _ArSurface extends StatefulWidget {
  const _ArSurface();

  @override
  State<_ArSurface> createState() => _ArSurfaceState();
}

class _ArSurfaceState extends State<_ArSurface> {
  static int _nextId = 1000;
  AndroidViewController? _controller;
  bool _created = false;
  bool _createScheduled = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Create here, not in initState: the controller factory reads
    // Directionality.of(context), which asserts before the first build.
    if (!_createScheduled) {
      _createScheduled = true;
      _create();
    }
  }

  Future<void> _create() async {
    final controller = PlatformViewsService.initExpensiveAndroidView(
      id: _nextId++,
      viewType: 'structura/ar_view',
      layoutDirection: Directionality.of(context),
      creationParams: null,
      creationParamsCodec: const StandardMessageCodec(),
    );
    controller.addOnPlatformViewCreatedListener((_) {
      if (mounted) setState(() => _created = true);
    });
    setState(() => _controller = controller);
    await controller.create();
  }

  @override
  void dispose() {
    _controller?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
      return const _ArSurfacePlaceholder();
    }
    final controller = _controller;
    if (controller == null || !_created) {
      return Container(
          color: const Color(0xFF0A0C10),
          child: const Center(
              child: SizedBox(
                  width: 26,
                  height: 26,
                  child: CircularProgressIndicator(strokeWidth: 2))));
    }
    return AndroidViewSurface(
      controller: controller,
      gestureRecognizers: const {},
      hitTestBehavior: PlatformViewHitTestBehavior.opaque,
    );
  }
}

class _ArSurfacePlaceholder extends StatelessWidget {
  const _ArSurfacePlaceholder();
  @override
  Widget build(BuildContext context) {
    return Container(
      color: const Color(0xFF0A0C10),
      child: const Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.camera_rear, color: Colors.white24, size: 48),
            SizedBox(height: 12),
            Text('AR depth view\n(native plugin surface)',
                textAlign: TextAlign.center,
                style: TextStyle(color: Colors.white24, height: 1.4)),
          ],
        ),
      ),
    );
  }
}
