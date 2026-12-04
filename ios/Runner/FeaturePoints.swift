import Foundation
import simd

/// FeaturePoints — the ARKit `rawFeaturePoints` accumulator (Android
/// FeaturePointCloud parity, FusionCore.kt): per-identifier sample history
/// with a robust-mean export.
///
/// Accumulation rule (mirrors the Android reference exactly):
///  - per identifier, up to [maxSamplesPerPoint] (100) world-space XYZ samples
///    are kept FIFO (the oldest sample is dropped when full);
///  - a track with fewer than [minSamplesForExport] (5) samples is NEVER
///    exported;
///  - the representative position is a ROBUST MEAN: pass 1 computes the plain
///    mean and the population standard deviation σ of the per-sample Euclidean
///    distances from that mean; samples farther than 2σ are discarded (σ == 0
///    means every distance is identical — no sample is an outlier relative to
///    the others — and a gate that would reject EVERY sample is ignored);
///    pass 2 recomputes the mean ONCE over the kept samples;
///  - the snapshot is float32 XYZ of every exported track, capped at
///    [exportCap] (8192) points; when more qualify, the tracks with the MOST
///    samples win (ties break on the identifier, ascending) — a deterministic
///    total order, so an identical accumulation history yields an identical
///    snapshot.
///
/// Pure Swift (no ARKit, no Flutter) so it stays unit-testable: the caller
/// feeds `ARFrame.rawFeaturePoints` identifiers + world positions each frame
/// on ONE thread (the session delegate) and resets it with the session.
final class FeaturePoints {

  /// One identifier's sample history: world-space XYZ samples, capped FIFO.
  private struct Track {
    var samples: [SIMD3<Float>] = []

    mutating func add(_ p: SIMD3<Float>, cap: Int) {
      if samples.count >= cap {
        samples.removeFirst() // FIFO: drop the OLDEST sample, append at the end
      }
      samples.append(p)
    }
  }

  let maxSamplesPerPoint: Int
  let minSamplesForExport: Int
  let exportCap: Int

  private var tracks: [UInt64: Track] = [:]

  /// Distinct identifiers that have been tracked at least once (monotonic
  /// until reset) — parity with Android's `featurePointsTracked` counter.
  private(set) var distinctIdsTracked = 0

  init(maxSamplesPerPoint: Int = 100,
       minSamplesForExport: Int = 5,
       exportCap: Int = 8192) {
    self.maxSamplesPerPoint = maxSamplesPerPoint
    self.minSamplesForExport = minSamplesForExport
    self.exportCap = exportCap
  }

  /// Feed one rawFeaturePoints frame: [identifiers][i] is the persistent id
  /// of the world-space XYZ triple [points][i]. Non-finite samples are
  /// skipped (a NaN would poison a track's mean forever). Extra identifiers
  /// beyond the points (or vice versa) are ignored.
  func add(identifiers: [UInt64], points: [SIMD3<Float>]) {
    let count = min(identifiers.count, points.count)
    for i in 0..<count {
      let p = points[i]
      guard p.x.isFinite, p.y.isFinite, p.z.isFinite else { continue }
      let id = identifiers[i]
      if tracks[id] == nil {
        tracks[id] = Track()
        distinctIdsTracked += 1
      }
      tracks[id]?.add(p, cap: maxSamplesPerPoint)
    }
  }

  /// Forget every track (new session).
  func reset() {
    tracks.removeAll()
    distinctIdsTracked = 0
  }

  /// Float XYZ triples of every exported track's robust mean (tracks with at
  /// least [minSamplesForExport] samples), capped at [exportCap] with the
  /// most-sampled tracks winning. Empty when nothing qualifies. The caller
  /// packs this float32 little-endian into the `liveFeaturePoints` key.
  func snapshot() -> [Float] {
    if tracks.isEmpty { return [] }
    struct Exported {
      let id: UInt64
      let samples: Int
      let xyz: SIMD3<Float>
    }
    var candidates: [Exported] = []
    candidates.reserveCapacity(tracks.count)
    for (id, track) in tracks {
      guard track.samples.count >= minSamplesForExport else { continue }
      guard let mean = robustMean(track) else { continue }
      candidates.append(Exported(id: id, samples: track.samples.count, xyz: mean))
    }
    if candidates.isEmpty { return [] }
    // Deterministic total order: most samples first, identifier ascending.
    candidates.sort { a, b in
      if a.samples != b.samples { return a.samples > b.samples }
      return a.id < b.id
    }
    if candidates.count > exportCap {
      candidates.removeLast(candidates.count - exportCap)
    }
    var out: [Float] = []
    out.reserveCapacity(candidates.count * 3)
    for c in candidates {
      out.append(c.xyz.x); out.append(c.xyz.y); out.append(c.xyz.z)
    }
    return out
  }

  /// Two-pass robust mean of one track (pass 1: plain mean + σ of the sample
  /// distances; pass 2: discard samples farther than 2σ, recompute the mean
  /// ONCE over the rest — Android FeaturePointCloud.robustMean parity).
  private func robustMean(_ track: Track) -> SIMD3<Float>? {
    let n = track.samples.count
    guard n > 0 else { return nil }
    var mean = SIMD3<Float>.zero
    for p in track.samples { mean += p }
    mean /= Float(n)
    var dists: [Float] = []
    dists.reserveCapacity(n)
    var sum: Float = 0
    var sumSq: Float = 0
    for p in track.samples {
      let d = simd_distance(p, mean)
      dists.append(d)
      sum += d
      sumSq += d * d
    }
    let meanD = sum / Float(n)
    let sigma = (sumSq / Float(n) - meanD * meanD).squareRoot()
    var kept = SIMD3<Float>.zero
    var k = 0
    if sigma > 0 {
      let gate = 2 * sigma
      for (i, p) in track.samples.enumerated() where dists[i] <= gate {
        kept += p
        k += 1
      }
    }
    if k == 0 {
      // σ == 0 (all distances identical — no relative outlier) or the gate
      // rejected every sample: keep all of them (Android parity).
      for p in track.samples { kept += p }
      k = n
    }
    return kept / Float(k)
  }
}
