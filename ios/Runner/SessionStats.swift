import Foundation

/// Session-quality accumulator — the iOS twin of Android's `SessionStats`
/// (android .../FusionCore.kt). It serializes to the EXACT same JSON object so
/// the finish/checkpoint `diagnostics` blob has the same `"sessionStats"` shape
/// on both platforms:
///
///     {"durationMs":…,"trackingMs":…,"trackingLostTransitions":…,
///      "depthMs":…,"freshDepthFrames":…}
///
/// Semantics (mirrored from the Kotlin original):
///  - `durationMs` — wall time EXCLUDING user-paused spans;
///  - `trackingMs` — the subset where camera.trackingState == .normal;
///  - `trackingLostTransitions` — count of .normal → not-.normal edges;
///  - `depthMs` — tracking time AFTER the first mesh/depth data arrived
///    (Android accrues it once a fresh depth frame has been seen; on iOS the
///    first LiDAR depth/mesh frame arms it);
///  - `freshDepthFrames` — frames that contributed geometry (a LiDAR depth
///    frame arrived while tracking was normal).
///
/// Accumulation happens in nanoseconds; reported values are whole milliseconds,
/// truncated — truncation can never invert depth ≤ tracking ≤ duration — and
/// the getters clamp defensively, so a finish during a pause or a tracking
/// loss can never produce negative or inverted values. iOS reads and writes
/// this only from the main thread (the ARSession delegate queue and the
/// Flutter platform channel both deliver there), but the lock is kept —
/// mirroring Android — so a future off-main reader can never race it.
final class SessionStats {
  private let lock = NSLock()
  private var armed = false          // false until the first sample anchors an active span
  private var paused = false         // user pause: nothing accumulates
  private var lastNanos: Int64 = 0   // previous sample time
  private var lastTracking = false   // tracking state at the previous sample
  private var geometryEverSeen = false // the first mesh/depth data has arrived
  private var durationNs: Int64 = 0
  private var trackingNs: Int64 = 0
  private var depthNs: Int64 = 0
  private var lostTransitions: Int64 = 0
  private var freshFrames: Int64 = 0

  /// Monotonic nanoseconds for `onFrame`/`onResume` sampling.
  static func nowNanos() -> Int64 {
    Int64(bitPattern: DispatchTime.now().uptimeNanoseconds)
  }

  /// Close and classify the interval since the previous sample by the state at
  /// its END (`tracking`/`geometrySeen` as of `nowNanos`). Before the first
  /// sample, and while paused, the sample only re-anchors: paused spans are
  /// excluded from every total, and a clock hiccup can never bill negative time.
  func onFrame(tracking: Bool, geometrySeen: Bool, nowNanos: Int64) {
    lock.lock(); defer { lock.unlock() }
    if armed && !paused {
      let delta = max(0, nowNanos - lastNanos)
      durationNs += delta
      if tracking {
        trackingNs += delta
        if geometryEverSeen { depthNs += delta }
      } else if lastTracking {
        lostTransitions += 1
      }
    }
    armed = true
    lastNanos = nowNanos
    lastTracking = tracking
    if geometrySeen { geometryEverSeen = true }
  }

  /// One frame that contributed geometry (freshDepthFrames parity).
  func onFreshFrame() {
    lock.lock(); defer { lock.unlock() }
    freshFrames += 1
  }

  /// User pause: stop accumulating until `onResume`.
  func onPause() {
    lock.lock(); defer { lock.unlock() }
    paused = true
  }

  /// Resume from a user pause: re-anchor so the paused span is never billed.
  func onResume(nowNanos: Int64) {
    lock.lock(); defer { lock.unlock() }
    paused = false
    armed = true
    lastNanos = nowNanos
  }

  /// Zero every accumulator (equivalent to a fresh instance).
  func reset() {
    lock.lock(); defer { lock.unlock() }
    armed = false; paused = false; lastNanos = 0
    lastTracking = false; geometryEverSeen = false
    durationNs = 0; trackingNs = 0; depthNs = 0
    lostTransitions = 0; freshFrames = 0
  }

  /// Clamped, truncated-millisecond view: 0 ≤ depthMs ≤ trackingMs ≤ durationMs.
  private func snapshotMs() -> (duration: Int64, tracking: Int64, depth: Int64) {
    lock.lock(); defer { lock.unlock() }
    let duration = max(0, durationNs)
    let tracking = min(max(0, trackingNs), duration)
    let depth = min(max(0, depthNs), tracking)
    return (duration / 1_000_000, tracking / 1_000_000, depth / 1_000_000)
  }

  var durationMs: Int64 { snapshotMs().duration }
  var trackingMs: Int64 { snapshotMs().tracking }
  var depthMs: Int64 { snapshotMs().depth }
  var trackingLostTransitions: Int64 {
    lock.lock(); defer { lock.unlock() }
    return lostTransitions
  }
  var freshDepthFrames: Int64 {
    lock.lock(); defer { lock.unlock() }
    return freshFrames
  }

  /// The exact top-level `"sessionStats"` diagnostics object: the five
  /// contract values as whole-millisecond JSON numbers, in contract order
  /// (byte-shape parity with Android's SessionStats.toJson).
  func toJson() -> String {
    lock.lock(); defer { lock.unlock() }
    let duration = max(0, durationNs)
    let tracking = min(max(0, trackingNs), duration)
    let depth = min(max(0, depthNs), tracking)
    return "{\"durationMs\":\(duration / 1_000_000)," +
        "\"trackingMs\":\(tracking / 1_000_000)," +
        "\"trackingLostTransitions\":\(lostTransitions)," +
        "\"depthMs\":\(depth / 1_000_000)," +
        "\"freshDepthFrames\":\(freshFrames)}"
  }
}
