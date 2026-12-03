import 'package:flutter/foundation.dart';

import 'live_fit.dart';
import 'plane_objects.dart';

/// vectorize/live_fit_isolate — the `compute` wrapper for the live fit.
///
/// The ONLY Flutter-importing file of the live-fit pair: the pure fitter
/// lives in `live_fit.dart` (isolate-safe, unit-tested directly); this file
/// just hops the fit off the UI thread so a heavy snapshot never janks the
/// camera HUD. Callers inject [LiveFitRunner] (tests run the pure function
/// synchronously instead).
typedef LiveFitRunner = Future<List<PrimitiveObject>> Function(
  LiveFitInput input, {
  PlaneFitOptions? options,
  required double voxelSizeMeters,
});

/// Run one live fit on a background isolate. The snapshot arrives ~1 Hz and
/// the fit is a few milliseconds per ten thousand points, but the UI thread
/// must never pay for the worst case — same discipline as ScanProcessor.
Future<List<PrimitiveObject>> runLiveFit(
  LiveFitInput input, {
  PlaneFitOptions? options,
  required double voxelSizeMeters,
}) {
  return compute(
    _runLiveFitIsolate,
    (input: input, options: options, voxelSizeMeters: voxelSizeMeters),
  );
}

/// Top-level entry point (a closure would not cross the isolate boundary
/// reliably); the record and its contents are all sendable types.
List<PrimitiveObject> _runLiveFitIsolate(
  ({LiveFitInput input, PlaneFitOptions? options, double voxelSizeMeters})
      message,
) =>
    fitLivePlanes(
      message.input,
      options: message.options,
      voxelSizeMeters: message.voxelSizeMeters,
    );
