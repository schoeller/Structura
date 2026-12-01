import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show AndroidViewSurfaceController, PlatformViewHitTestBehavior;
import 'package:flutter/services.dart';
import 'package:geolocator/geolocator.dart';
import 'package:permission_handler/permission_handler.dart';

import '../capture/capture_channel.dart';
import '../mesh/scan_processor.dart';
import '../model/scan.dart';
import '../storage/scan_store.dart';
import 'theme.dart';
import 'viewer_screen.dart';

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

class _CaptureScreenState extends State<CaptureScreen> {
  final _channel = CaptureChannel.instance;
  StreamSubscription<CaptureEvent>? _sub;
  double _coverage = 0;
  int _vertexCount = 0;
  String? _status;

  /// Loop-closure seam offset (metres) once the walk returned to its start —
  /// shown in the HUD and shipped with the scan metadata.
  double? _loopDrift;
  bool _scanning = false;
  bool _finishing = false;
  ProcessStage? _processStage;
  ScanGeo? _scanGeo;
  // Capture preset: small objects need fine voxels + short range; rooms need
  // the opposite. Feeds straight into the native fusion parameters.
  bool _objectPreset = false;

  @override
  void initState() {
    super.initState();
    _begin();
  }

  Future<void> _begin() async {
    // ARCore needs the runtime camera permission before the session can resume.
    final status = await Permission.camera.request();
    if (!status.isGranted) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('Camera permission is required to scan.')));
      Navigator.of(context).pop();
      return;
    }
    // Opt-in geotag: position + compass at session start give the full
    // ARCore-world → East-North-Up alignment (see ScanGeo). Never blocks,
    // never fails a scan.
    _scanGeo = await _fetchGeo();
    await _channel.start(
      voxelSizeMeters: _objectPreset ? 0.005 : 0.03,
      minDepthMeters: _objectPreset ? 0.15 : 0.2,
      maxDepthMeters: _objectPreset ? 2.5 : 12.0,
    );
    _sub = _channel.events().listen((e) {
      if (!mounted) return;
      setState(() {
        _coverage = e.coverage;
        _vertexCount = e.vertexCount;
        if (e.status != null) _status = e.status;
        if (e.loopClosed) _loopDrift = e.driftMeters;
      });
      // Loop closure is a one-shot, worth saying out loud: the seam at the
      // end of this scan is measured, and processing will fuse it.
      if (e.loopClosed && e.driftMeters != null && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              'Loop closed — the start seam is off by '
              '${(e.driftMeters! * 100).toStringAsFixed(0)} cm; '
              'processing will fuse the overlap.',
            ),
          ),
        );
      }
    });
    setState(() => _scanning = true);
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
      // 1. Native fuses + returns the RAW scan.
      final raw = await _channel.finish();
      // 2. Process it — the step that was missing. Raw depth fusion is dense and
      //    noisy; ScanProcessor welds, de-speckles, decimates, and rebuilds
      //    normals on a background isolate before the viewer sees it. Quality-tuned.
      final scan = await ScanProcessor.process(
        raw,
        onStage: (stage) {
          if (mounted) setState(() => _processStage = stage);
        },
        onDrift: (factor, merged) {
          // De-drift fired during the pipeline — say so honestly, with the
          // measured duplication factor, not a vague "cleaned" message.
          if (mounted && merged) {
            ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                content: Text(
                    'Drift doubling detected (${factor.toStringAsFixed(1)}× overlap) — '
                    'fused the overlapping copies into one surface.')));
          }
        },
      );
      // Auto-save: a finished scan is never lost to a forgotten tap. Assign
      // the geotag (if any), persist, and surface failures without blocking.
      // Simulated scans stay unsaved — they're demos, not captures.
      scan.geo = _scanGeo;
      if (!_channel.simulate) {
        try {
          await ScanStore.save(scan);
        } catch (e) {
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(content: Text('Scan could not be saved: $e')));
          }
        }
      }
      if (!mounted) return;
      Navigator.of(context).pushReplacement(
        MaterialPageRoute(builder: (_) => ViewerScreen(scan: scan)),
      );
    } catch (e) {
      // Never wedge the capture screen on a fuse/process failure — surface it and
      // let the user retry or cancel.
      if (!mounted) return;
      setState(() {
        _finishing = false;
        _processStage = null;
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
                  // Capture preset: voxel size + depth range for the fusion.
                  SegmentedButton<bool>(
                    segments: const [
                      ButtonSegment(value: false, label: Text('Room')),
                      ButtonSegment(value: true, label: Text('Object')),
                    ],
                    selected: {_objectPreset},
                    showSelectedIcon: false,
                    onSelectionChanged: _scanning
                        ? null
                        : (s) => setState(() => _objectPreset = s.first),
                  ),
                  const SizedBox(width: Insets.s),
                  _CoverageChip(coverage: _coverage, verts: _vertexCount),
                ],
              ),
            ),
          ),

          // bottom controls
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

  static String _fmt(int n) => n >= 1000 ? '${(n / 1000).toStringAsFixed(1)}k' : '$n';
}

class _CaptureButton extends StatelessWidget {
  const _CaptureButton({
    required this.scanning,
    required this.onFinish,
    this.status,
    this.loopDrift,
  });
  final bool scanning;
  final VoidCallback onFinish;

  /// Native capture state (AR session / tracking / depth), from the plugin.
  /// Shown so the camera area is never a black box — if depth or tracking
  /// stalls, this says why.
  final String? status;

  /// Loop-closure seam offset (metres) once the walk returned to start.
  final double? loopDrift;

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (status != null) ...[
          Text(status!,
              textAlign: TextAlign.center,
              style: const TextStyle(color: Color(0xFFFFB454), fontSize: 12)),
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
