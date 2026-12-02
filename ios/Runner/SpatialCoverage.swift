import Foundation

/// One live coverage snapshot — the iOS twin of Android's `SpatialCoverage`
/// data class: which directions around the scan have been observed, expressed
/// as eight wall-sector scores plus a floor and a ceiling score.
///
/// IMPORTANT SEMANTICS (identical to Android): the scores are RELATIVE TO THE
/// SCAN ITSELF, not an absolute percentage of the room. A sector is "full"
/// (1.0) once it matches the typical (median) observed sector density of THIS
/// scan. The value answers "which directions around me have I looked at",
/// never "how much of the room is captured".
struct SpatialCoverageResult {
  /// 8 wall-sector scores in [0,1]; sector i spans bearings [45°·i, 45°·(i+1)).
  var sectors: [Float]
  /// Floor-band score in [0,1] (relative, same doctrine as `sectors`).
  var floor: Float
  /// Ceiling-band score in [0,1] (relative, same doctrine as `sectors`).
  var ceiling: Float
}

/// The pure, device-free maths behind `SpatialCoverageResult` — a faithful
/// port of android `SpatialCoverageMath` (same conventions, same numbers).
///
/// Convention: the world frame's −Z is the direction the phone faced at
/// session start, +X to its right, +Y up. Bearing 0° = initial facing,
/// 90° = right, 180° = behind, 270° = left. Elevation e is measured from the
/// origin's horizontal plane: walls live in −30° < e ≤ +30°, the floor at
/// e ≤ −30°, the ceiling at e > +30°.
enum SpatialCoverageMath {

  static let sectorCount = 8

  /// Degrees per wall sector (360 / sectorCount).
  static let sectorDeg = 45.0

  /// Elevation band edges: floor at e ≤ −30°, ceiling at e > +30°.
  static let floorBandDeg = -30.0
  static let ceilingBandDeg = 30.0

  /// Points closer than this (XZ radius) to the coverage origin are the
  /// camera's own position — no meaningful bearing — and are ignored.
  static let minHorizontalMeters: Float = 0.2

  /// Cap on surface points sampled per coverage pass / kept per session.
  static let maxSurfaceSamples = 20_000

  /// Bearing of (dx, dz) in degrees [0,360): 0 = −Z (initial facing), 90 = +X.
  /// `atan2(dx, −dz)` — the exact Android formula.
  static func bearingDeg(dx: Float, dz: Float) -> Double {
    let rad = atan2f(dx, -dz)
    var deg = Double(rad) * 180.0 / Double.pi
    deg = deg.truncatingRemainder(dividingBy: 360.0)
    if deg < 0 { deg += 360.0 }
    return deg
  }

  /// Wall-sector index [0,7] for a bearing in [0,360).
  static func sectorIndex(forBearing bearingDeg: Double) -> Int {
    let idx = Int(floor(bearingDeg / sectorDeg))
    return min(max(idx, 0), sectorCount - 1)
  }

  /// Yaw of the camera's forward vector in the same convention as
  /// `bearingDeg` (0 = the direction the phone faced at session start).
  static func cameraYawDeg(forwardX: Float, forwardZ: Float) -> Double {
    bearingDeg(dx: forwardX, dz: forwardZ)
  }

  /// Coverage of a set of observed surface points (interleaved xyz), with the
  /// origin derived from the points themselves:
  ///
  ///     origin = (median X, mean Y, median Z)
  ///
  /// MEDIAN (not centroid) for X/Z — a one-sided wall drags a centroid to
  /// itself, while the median stays with the bulk of the structure; the height
  /// is the MEAN, which tracks where the scan's mass vertically sits.
  static func compute(_ surfacePointsXyz: [Float]) -> SpatialCoverageResult {
    let n = surfacePointsXyz.count / 3
    if n == 0 {
      return SpatialCoverageResult(sectors: [Float](repeating: 0, count: sectorCount),
                                   floor: 0, ceiling: 0)
    }
    var xs = [Float](), zs = [Float]()
    xs.reserveCapacity(n); zs.reserveCapacity(n)
    var ySum = 0.0
    for i in 0..<n {
      xs.append(surfacePointsXyz[3 * i])
      zs.append(surfacePointsXyz[3 * i + 2])
      ySum += Double(surfacePointsXyz[3 * i + 1])
    }
    xs.sort(); zs.sort()
    return computeWithOrigin(surfacePointsXyz,
                             originX: medianOfSorted(xs),
                             originY: Float(ySum / Double(n)),
                             originZ: medianOfSorted(zs))
  }

  /// Coverage with an explicit origin — what `compute` delegates to.
  static func computeWithOrigin(_ surfacePointsXyz: [Float],
                                originX: Float, originY: Float, originZ: Float
  ) -> SpatialCoverageResult {
    var counts = [Int](repeating: 0, count: sectorCount)
    var floorCount = 0
    var ceilingCount = 0
    let n = surfacePointsXyz.count / 3
    for i in 0..<n {
      let dx = surfacePointsXyz[3 * i] - originX
      let dy = surfacePointsXyz[3 * i + 1] - originY
      let dz = surfacePointsXyz[3 * i + 2] - originZ
      let horizontal = sqrtf(dx * dx + dz * dz)
      if horizontal < minHorizontalMeters { continue } // the camera's own position
      let e = Double(atan2f(dy, horizontal)) * 180.0 / Double.pi
      if e <= floorBandDeg {
        floorCount += 1
      } else if e > ceilingBandDeg {
        ceilingCount += 1
      } else {
        counts[sectorIndex(forBearing: bearingDeg(dx: dx, dz: dz))] += 1
      }
    }
    let wallTotal = counts.reduce(0, +)
    return SpatialCoverageResult(
      sectors: sectorScores(counts),
      floor: bandScore(bandCount: floorCount, wallCount: wallTotal),
      ceiling: bandScore(bandCount: ceilingCount, wallCount: wallTotal))
  }

  /// Wall-sector scores, RELATIVE to the scan itself: full (1.0) at the median
  /// count of the NON-EMPTY sectors, linear below, 0 where nothing was seen.
  private static func sectorScores(_ counts: [Int]) -> [Float] {
    var sectors = [Float](repeating: 0, count: sectorCount)
    let nonEmpty = counts.filter { $0 > 0 }.sorted()
    if nonEmpty.isEmpty { return sectors }
    let medianCount =
        Double(nonEmpty[(nonEmpty.count - 1) / 2] + nonEmpty[nonEmpty.count / 2]) / 2.0
    if medianCount <= 0.0 { return sectors }
    for i in 0..<sectorCount {
      sectors[i] = Float(min(Double(counts[i]) / medianCount, 1.0))
    }
    return sectors
  }

  /// Floor/ceiling band score: half as many points as the wall total counts as
  /// fully observed. No wall points → any observed band point scores full.
  private static func bandScore(bandCount: Int, wallCount: Int) -> Float {
    if wallCount <= 0 { return bandCount > 0 ? 1.0 : 0.0 }
    return Float(min(Double(bandCount) / (0.5 * Double(wallCount)), 1.0))
  }

  /// Median of an ALREADY-SORTED array (average of the two middle values).
  private static func medianOfSorted(_ sorted: [Float]) -> Float {
    let m = sorted.count / 2
    return sorted.count % 2 == 1 ? sorted[m] : (sorted[m - 1] + sorted[m]) / 2
  }
}
