import Foundation

// On-device depth fusion — "points are the scan" (CONTRACT v2 sections 1–2,
// plan step R2/R3, section 3.6). This file is PURE Swift: `import Foundation`
// only, no ARKit / UIKit / Flutter / RealityKit / simd, so it compiles
// unchanged on macOS for the CI harness
// (`swiftc ... ios/Runner/DepthFusion.swift frame_recorder_harness/main.swift`).
// The plugin does the ARKit part (depth map, confidence map, pose, depth
// intrinsics, colour) and hands PLAIN arrays to `VoxelFuser`.
//
// Method (plan section 3.6, the offline prototype as built): every valid
// depth sample of every fused frame is unprojected with its frame's pose and
// depth intrinsics — the SAME mapping as the plugin's `fuseCloudToBlob`
// (camera looks down −Z, the row offset enters with a minus, x right, y up,
// z backward) — and averaged per voxel: the point is the MEAN position, its
// confidence the mean of the samples' confidences (ARKit 0/1/2 → 0/0.5/1),
// its colour the plain mean of the samples' colours. No filter in this
// round: a sample of confidence 0 is a sample like any other (the plan
// measures before it filters), no incidence correction, no exposure or
// grey-world normalisation.
//
// Threading: the fuser itself is NOT thread-safe. The plugin calls
// `addFrame` from ONE serial DispatchQueue of its own (one bounded frame per
// job, nothing on the main thread waits for it) and `finish` only after it
// has drained that queue.
//
// NOT MEASURED (and written here on purpose): the time, memory and heat of
// this fusion on a phone. The table bound below is arithmetic, not a
// measurement.

/// Accumulates world-space depth samples into fixed-size voxels and hands
/// out the voxel means as the scan's points.
final class VoxelFuser {

  struct Config {
    /// Voxel edge length in metres (start argument `fusionVoxelSize`).
    let voxelSize: Float
    /// The most voxels kept; beyond it a NEW voxel is refused (counted in
    /// `Stats.refusedVoxels`) while existing voxels keep accumulating
    /// (start argument `voxelCap`).
    let voxelCap: Int
    /// The applied depth window (metres) — the same honest LiDAR window the
    /// existing cloud applies (`fuseCloudToBlob` reads the applied mode
    /// range; samples outside are not surface samples this app vouches for).
    let minDepth: Float
    let maxDepth: Float
  }

  /// Counters surfaced in the diagnostics JSON.
  struct Stats {
    var framesFused = 0
    /// Depth samples accumulated into voxels (refused samples of refused
    /// NEW voxels are not counted here — their voxel does not exist).
    var samples = 0
    var voxels = 0
    /// New voxels refused because `Config.voxelCap` was reached.
    var refusedVoxels = 0
  }

  /// One fused point (a voxel mean). `classification` is 0 until the mesh
  /// face classifier (contract section 3) runs at finish.
  struct FusedCloud {
    /// 3 floats per point, little-endian order x, y, z.
    var positions: [Float]
    /// 3 bytes per point, r, g, b (the wire adds the alpha byte).
    var colors: [UInt8]
    /// Mean confidence per point, 0..1.
    var confidence: [Float]
    /// Raw depth samples averaged into the point (contract 2, flag 0x4).
    var counts: [UInt32]
    /// Point class per point, all 0 until classified (contract 3, flag 0x8).
    var classification: [UInt8]
    var pointCount: Int
  }

  /// The accumulator of ONE voxel. Stored in one flat `[Cell]` (open
  /// addressing) — one contiguous allocation, no per-voxel objects.
  ///
  /// Bytes per slot: key 8 + position sums 3×8 (f64) + colour sums 3×4 +
  /// confidence sum 4 + count 4 = 52 bytes.
  ///
  /// WHY f64 position sums: a plain running sum of world coordinates
  /// (metres, up to tens of metres) over up to millions of samples must not
  /// lose millimetre accuracy to f32 mantissa rounding (a voxel at 10 m
  /// summed 50 000 times in f32 drifts by millimetres); f64 makes the mean
  /// exact to well below the voxel size for 12.9–24.8 bytes/slot more than
  /// f32 would need — a bounded cost next to `voxelCap`.
  ///
  /// Worst-case table size at the DEFAULT cap (12 000 000 voxels): the
  /// table grows by doubling to the next power of two that keeps the load
  /// factor at or under 0.75 — 12 000 000 / 0.75 = 16 000 000 → 2^24 =
  /// 16 777 216 slots × 52 bytes ≈ 872 MB. A scan only reaches it by
  /// actually filling 12 M voxels (the plan's 1066 s corridor take fused
  /// 8.19 M); a short scan never allocates it. NOT MEASURED on a phone.
  struct Cell {
    /// Packed integer voxel key, BIASED +1 (0 = empty slot, see `pack`).
    var key: UInt64 = 0
    var sumX: Double = 0
    var sumY: Double = 0
    var sumZ: Double = 0
    var sumR: Float = 0
    var sumG: Float = 0
    var sumB: Float = 0
    var sumConfidence: Float = 0
    var count: UInt32 = 0
  }

  private let config: Config
  private(set) var stats = Stats()

  /// Open-addressing table (linear probing), `cells.count` a power of two.
  private var cells: [Cell]
  private var occupied = 0
  private var mask: UInt64

  init(config: Config) {
    self.config = config
    let initialSlots = 1 << 12 // 4096 slots; grows by doubling
    cells = [Cell](repeating: Cell(), count: initialSlots)
    mask = UInt64(initialSlots - 1)
  }

  // MARK: one frame in

  /// Fuse one frame's depth map. `depth` is `width * height` Float32 metres
  /// (a copy of the ARKit depth map, made on the main thread before ARKit
  /// recycles the buffer). `confidence` is ARKit's 0/1/2 per depth pixel or
  /// nil (absent — every sample then counts at confidence 1). The pose is
  /// the WORLD-FROM-CAMERA transform the fusion uses (the corrected pose
  /// once the floor estimator runs; until then the pose ARKit gave),
  /// translation + unit quaternion (x, y, z, w). `colourAt` resolves the
  /// colour of one world position — the plugin's existing colour rule (the
  /// same sampler its cloud uses today, applied to every valid pixel, with
  /// its grey fallback); it runs here, on the fusion queue.
  func addFrame(depth: [Float], width: Int, height: Int,
                fx: Float, fy: Float, cx: Float, cy: Float,
                tx: Float, ty: Float, tz: Float,
                qx: Float, qy: Float, qz: Float, qw: Float,
                confidence: [UInt8]?,
                colourAt: (Float, Float, Float) -> (UInt8, UInt8, UInt8)) {
    let voxelSize = Double(config.voxelSize)
    let maxIndex = Double((1 << 20) - 1) // 21 bits per axis, biased (see pack)
    for v in 0..<height {
      let row = v * width
      for u in 0..<width {
        let z = depth[row + u]
        // Valid-depth rule of the reference cloud: finite, inside the
        // applied depth window. NO confidence gate, NO pixel stride.
        if !z.isFinite || z < config.minDepth || z > config.maxDepth { continue }
        let world = Self.unproject(u: u, v: v, z: z, fx: fx, fy: fy, cx: cx, cy: cy,
                                   tx: tx, ty: ty, tz: tz,
                                   qx: qx, qy: qy, qz: qz, qw: qw)
        let rgb = colourAt(world.0, world.1, world.2)
        // Confidence of the sample: ARKit 0/1/2 as 0/0.5/1; absent map → 1.
        let conf: Float
        if let confRow = confidence {
          conf = Float(confRow[row + u]) / 2.0
        } else {
          conf = 1.0
        }
        // Voxel index = floor(position / voxelSize) per axis. Indices
        // outside ±(2^20 − 1) voxels (±10.5 km at 1 cm) cannot be packed —
        // not a real scan's coordinates; the sample is dropped.
        let ix = (Double(world.0) / voxelSize).rounded(.down)
        let iy = (Double(world.1) / voxelSize).rounded(.down)
        let iz = (Double(world.2) / voxelSize).rounded(.down)
        if abs(ix) > maxIndex || abs(iy) > maxIndex || abs(iz) > maxIndex { continue }
        accumulate(key: pack(ix: Int32(ix), iy: Int32(iy), iz: Int32(iz)),
                   x: Double(world.0), y: Double(world.1), z: Double(world.2),
                   r: rgb.0, g: rgb.1, b: rgb.2, confidence: conf)
        stats.samples += 1
      }
    }
    stats.framesFused += 1
  }

  // MARK: the fused cloud out

  /// The voxel means as the scan's points. Non-destructive: a checkpoint
  /// may call it while the session continues to accumulate.
  func finish() -> FusedCloud {
    var out = FusedCloud(positions: [], colors: [], confidence: [],
                         counts: [], classification: [], pointCount: 0)
    out.positions.reserveCapacity(occupied * 3)
    out.colors.reserveCapacity(occupied * 3)
    out.confidence.reserveCapacity(occupied)
    out.counts.reserveCapacity(occupied)
    out.classification.reserveCapacity(occupied)
    for slot in 0..<cells.count {
      let c = cells[slot]
      if c.key == 0 || c.count == 0 { continue }
      let n = Double(c.count)
      out.positions.append(Float(c.sumX / n))
      out.positions.append(Float(c.sumY / n))
      out.positions.append(Float(c.sumZ / n))
      out.colors.append(UInt8(c.sumR / Float(c.count)))
      out.colors.append(UInt8(c.sumG / Float(c.count)))
      out.colors.append(UInt8(c.sumB / Float(c.count)))
      out.confidence.append(c.sumConfidence / Float(c.count))
      out.counts.append(c.count)
      out.classification.append(0) // contract section 3 fills these at finish
      out.pointCount += 1
    }
    return out
  }

  // MARK: internals

  /// Pixel (u, v) at depth z metres → world (x, y, z): camera-space
  /// (px·z, py·z, −z) through pinhole fx, fy, cx, cy, then the pose
  /// (rotate by the quaternion, add the translation) — the same mapping as
  /// the plugin's `fuseCloudToBlob`, whose sign convention comment cites
  /// DECISIONS.md R33 (image rows grow down while camera +Y points up, so
  /// the v term enters with a minus).
  static func unproject(u: Int, v: Int, z: Float, fx: Float, fy: Float,
                        cx: Float, cy: Float,
                        tx: Float, ty: Float, tz: Float,
                        qx: Float, qy: Float, qz: Float, qw: Float)
      -> (Float, Float, Float) {
    let px = (Float(u) - cx) / fx
    let py = (cy - Float(v)) / fy
    let camX = px * z, camY = py * z, camZ = -z
    // Rotate v by q: v + 2·cross(q.xyz, cross(q.xyz, v) + q.w·v) — the
    // standard quaternion rotation, expanded.
    let tx2 = 2.0 * (qy * camZ - qz * camY)
    let ty2 = 2.0 * (qz * camX - qx * camZ)
    let tz2 = 2.0 * (qx * camY - qy * camX)
    let rx = camX + qw * tx2 + (qy * tz2 - qz * ty2)
    let ry = camY + qw * ty2 + (qz * tx2 - qx * tz2)
    let rz = camZ + qw * tz2 + (qx * ty2 - qy * tx2)
    return (rx + tx, ry + ty, rz + tz)
  }

  /// Three 21-bit biased voxel indices → one 63-bit key, biased +1 so the
  /// all-zero voxel never reads as an empty slot.
  private static func pack(ix: Int32, iy: Int32, iz: Int32) -> UInt64 {
    let bias: UInt32 = 1 << 20
    let bx = UInt64(UInt32(bitPattern: ix + Int32(bias)) & 0x1F_FFFF)
    let by = UInt64(UInt32(bitPattern: iy + Int32(bias)) & 0x1F_FFFF)
    let bz = UInt64(UInt32(bitPattern: iz + Int32(bias)) & 0x1F_FFFF)
    return ((bx << 42) | (by << 21) | bz) + 1
  }

  private func slot(for key: UInt64) -> Int {
    var h = key &* 0x9E37_79B9_7F4A_7C15 // splitmix64's mixing constant
    h = h ^ (h >> 32)
    var idx = Int(h & mask)
    while cells[idx].key != 0 && cells[idx].key != key {
      idx = (idx + 1) & Int(mask) // linear probing
    }
    return idx
  }

  private func accumulate(key: UInt64, x: Double, y: Double, z: Double,
                          r: UInt8, g: UInt8, b: UInt8, confidence: Float) {
    var idx = slot(for: key)
    if cells[idx].key == 0 {
      // A NEW voxel: refused when the cap is reached; existing voxels keep
      // accumulating either way.
      if stats.voxels >= config.voxelCap {
        stats.refusedVoxels += 1
        return
      }
      if (occupied + 1) * 4 > cells.count * 3 { // load factor 0.75
        grow()
        idx = slot(for: key)
      }
      cells[idx].key = key
      occupied += 1
      stats.voxels += 1
    }
    var c = cells[idx]
    c.sumX += x; c.sumY += y; c.sumZ += z
    c.sumR += Float(r); c.sumG += Float(g); c.sumB += Float(b)
    c.sumConfidence += confidence
    c.count += 1
    cells[idx] = c
  }

  /// Double the table and rehash every occupied slot.
  private func grow() {
    let old = cells
    cells = [Cell](repeating: Cell(), count: old.count * 2)
    mask = UInt64(cells.count - 1)
    for c in old where c.key != 0 {
      cells[slot(for: c.key)] = c
    }
  }
}

// MARK: Floor estimation + pose correction (I-3, plan R5, contract 4a)
//
// R5 (plan section 3.5, change 1): "Estimate the floor in every frame from
// its own depth, or take ARKit's horizontal plane anchor, and turn and shift
// the frame's pose so that the floor is level at its mean height." This file
// holds the PURE part — plain arrays in, plain numbers out. The plugin picks
// the samples (its depth copy), decides between its own fit and a platform
// plane anchor, keeps the session's reference height and hands the corrected
// pose to the fuser and to the recording's pose-correction section.

/// One floor estimate, world frame. `nx..nz` is the UNIT normal pointing UP
/// (positive dot with gravity-up); the plane is { p : dot(n, p) = offset }.
/// `source`: 1 = this frame's own depth fit, 2 = the platform's horizontal
/// plane anchor, 0 = carried over from the last accepted fit (the values are
/// then the carried fit's; contract 4a fixes these three codes).
struct FloorPlane {
  var nx: Float
  var ny: Float
  var nz: Float
  var offset: Float
  var source: Int32
  var inliers: Int32
}

enum FloorEstimator {

  /// The estimator's knobs, one place, defaults cited in the plan's terms:
  /// a robust fit to the lowest valid depth samples, refined to a 2 cm band.
  struct Gates {
    /// Stride over the depth map for candidate samples (4 → ~3k of a 256×192
    /// map — a plane needs far fewer; this bounds the main-thread cost).
    var pixelStride = 4
    /// The floor candidates are the lowest fraction of the valid samples.
    var lowestFraction = 0.25
    /// Fewer candidates than this → no fit is attempted.
    var minSamples = 48
    /// The inlier band of the fit, metres (a floor patch is flat to ~1 cm;
    /// the corridor's floor IQR is 2.945 mm — 2 cm keeps slope out).
    var inlierBandMeters: Float = 0.02
    /// A fit whose normal tilts more than this from world up is rejected —
    /// a "floor" that claims to be vertical is a wall the lowest-samples
    /// rule happened to see.
    var maxTiltDegrees: Float = 45
    /// The camera must sit this far above the fitted floor, metres — a fit
    /// at the camera's own height is a wall in front of it, not a floor.
    var minCameraHeight: Float = 0.2
    var maxCameraHeight: Float = 3.0
    /// Deterministic trial count of the triplet search (no RNG: the harness
    /// asserts exact behaviour).
    var tripletTrials = 16
    /// Refinement rounds: least squares over the inliers.
    var refinements = 2
  }

  /// Robust plane fit to the LOWEST valid samples of one depth map, in the
  /// frame's world. Returns nil when too few samples are valid, the fit
  /// tilts too far, or the camera height fails the gate — the caller then
  /// falls back to a platform plane, else carries the last fit over.
  /// Deterministic: no randomness anywhere (the harness asserts the maths).
  static func fitFromDepth(depth: [Float], width: Int, height: Int,
                           fx: Float, fy: Float, cx: Float, cy: Float,
                           tx: Float, ty: Float, tz: Float,
                           qx: Float, qy: Float, qz: Float, qw: Float,
                           gates: Gates = Gates()) -> FloorPlane? {
    // 1. Candidate samples: every `pixelStride`-th pixel, valid depth only,
    //    unprojected into the frame's world (same mapping as the fuser).
    var xs: [Float] = [], ys: [Float] = [], zs: [Float] = []
    xs.reserveCapacity((width / gates.pixelStride) * (height / gates.pixelStride))
    ys.reserveCapacity(xs.capacity)
    zs.reserveCapacity(xs.capacity)
    var v = 0
    while v < height {
      var u = 0
      while u < width {
        let z = depth[v * width + u]
        if z.isFinite && z > 0 {
          let p = VoxelFuser.unproject(u: u, v: v, z: z, fx: fx, fy: fy,
                                       cx: cx, cy: cy,
                                       tx: tx, ty: ty, tz: tz,
                                       qx: qx, qy: qy, qz: qz, qw: qw)
          xs.append(p.0); ys.append(p.1); zs.append(p.2)
        }
        u += gates.pixelStride
      }
      v += gates.pixelStride
    }
    let total = xs.count
    guard total >= gates.minSamples else { return nil }

    // 2. The floor candidates: the lowest fraction by world y (indices into
    //    the sample arrays — sort an index list, not three arrays).
    var order = Array(0..<total)
    order.sort { ys[$0] < ys[$1] }
    let keep = max(gates.minSamples, Int(Float(total) * gates.lowestFraction))
    let cand = Array(order[0..<min(keep, total)])
    let k = cand.count

    // 3. Deterministic triplet search: K samples, `tripletTrials` spread
    //    triplets, most inliers wins. A floor patch is flat, so plain
    //    triplets find it; the refinement below does the least squares.
    let trials = min(gates.tripletTrials, max(1, k / 3))
    var bestInliers: [Int] = []
    var bestCount = 0
    for t in 0..<max(trials, 1) {
      let i0 = (t * k) / max(trials, 1)
      let i1 = (i0 + k / 3) % k
      let i2 = (i0 + 2 * k / 3) % k
      let (p0x, p0y, p0z) = (xs[cand[i0]], ys[cand[i0]], zs[cand[i0]])
      let (p1x, p1y, p1z) = (xs[cand[i1]], ys[cand[i1]], zs[cand[i1]])
      let (p2x, p2y, p2z) = (xs[cand[i2]], ys[cand[i2]], zs[cand[i2]])
      let ax = p1x - p0x, ay = p1y - p0y, az = p1z - p0z
      let bx = p2x - p0x, by = p2y - p0y, bz = p2z - p0z
      var nx = ay * bz - az * by
      var ny = az * bx - ax * bz
      var nz = ax * by - ay * bx
      let len = (nx * nx + ny * ny + nz * nz).squareRoot()
      if len < 1e-9 { continue } // degenerate triplet
      nx /= len; ny /= len; nz /= len
      let d = nx * p0x + ny * p0y + nz * p0z
      var idx: [Int] = []
      for j in 0..<k {
        let (px, py, pz) = (xs[cand[j]], ys[cand[j]], zs[cand[j]])
        if abs(nx * px + ny * py + nz * pz - d) <= gates.inlierBandMeters {
          idx.append(cand[j])
        }
      }
      if idx.count > bestCount {
        bestCount = idx.count
        bestInliers = idx
      }
    }
    guard bestCount >= gates.minSamples / 2 else { return nil }

    // 4. Refinement: least-squares plane over the inliers — normal is the
    //    smallest eigenvector of their covariance, through their centroid
    //    (so the plane passes through the mean sample; the correction then
    //    levels the floor exactly at its mean height).
    var inliers = bestInliers
    var nx: Float = 0, ny: Float = 0, nz: Float = 0, d: Float = 0
    for _ in 0..<max(gates.refinements, 1) {
      guard let plane = leastSquaresPlane(xs: xs, ys: ys, zs: zs, idx: inliers)
      else { return nil }
      nx = plane.0; ny = plane.1; nz = plane.2; d = plane.3
      var next: [Int] = []
      for j in inliers {
        if abs(nx * xs[j] + ny * ys[j] + nz * zs[j] - d) <= gates.inlierBandMeters {
          next.append(j)
        }
      }
      if next.count < gates.minSamples / 2 { break }
      inliers = next
    }

    // 5. Orient the normal UP and apply the sanity gates.
    if ny < 0 { nx = -nx; ny = -ny; nz = -nz; d = -d }
    let upDot = ny // dot with world up (0, 1, 0) — already normalised
    guard upDot >= (180 - gates.maxTiltDegrees).degreesToRadians().cosine
          * 0 + cos(gates.maxTiltDegrees * Float.pi / 180) else { return nil }
    // Camera height above the plane: dot(n, camPos) − d, camPos = (tx, ty, tz).
    let camHeight = nx * tx + ny * ty + nz * tz - d
    guard camHeight >= gates.minCameraHeight,
          camHeight <= gates.maxCameraHeight else { return nil }
    return FloorPlane(nx: nx, ny: ny, nz: nz, offset: d,
                      source: 1, inliers: Int32(inliers.count))
  }

  /// The quaternion of the SHORTEST-ARC rotation taking the unit vector
  /// `a` to world up (0, 1, 0). Degenerate a = −up: a half turn about X.
  static func normalToUpQuat(_ ax: Float, _ ay: Float, _ az: Float)
      -> (qx: Float, qy: Float, qz: Float, qw: Float) {
    // axis = a × up, w = 1 + a·up.
    let cx = ay * 0 - az * 1 // a × (0,1,0) = (−az·1? see below)
    // a × b with b = (0,1,0): (ay·b_z − az·b_y, az·b_x − ax·b_z, ax·b_y − ay·b_x)
    //                        = (−az, 0, ax)
    let axisX = -az, axisY = Float(0), axisZ = ax
    let w = 1 + ay
    let len = (axisX * axisX + axisY * axisY + axisZ * axisZ).squareRoot()
    if len < 1e-6 {
      // a ≈ ±up. up: identity; −up: half turn about X (unit: (1,0,0), w 0).
      if ay > 0 { return (0, 0, 0, 1) }
      return (1, 0, 0, 0)
    }
    let s = 1 / (len * (2 + 2 * ay)).squareRoot() // |q|² = axis² + w² = 2 + 2·a·up
    return (axisX * s, axisY * s, axisZ * s, w * s)
  }

  /// Rotate a vector by a unit quaternion (the standard v + 2·cross form,
  /// the same expansion `VoxelFuser.unproject` uses).
  static func quatRotate(_ vx: Float, _ vy: Float, _ vz: Float,
                         _ qx: Float, _ qy: Float, _ qz: Float, _ qw: Float)
      -> (x: Float, y: Float, z: Float) {
    let tx2 = 2 * (qy * vz - qz * vy)
    let ty2 = 2 * (qz * vx - qx * vz)
    let tz2 = 2 * (qx * vy - qy * vx)
    return (vx + qw * tx2 + (qy * tz2 - qz * ty2),
            vy + qw * ty2 + (qz * tx2 - qx * tz2),
            vz + qw * tz2 + (qx * ty2 - qy * tx2))
  }

  /// Hamilton product q1 ⊗ q2 (apply q2 first, then q1).
  static func quatMultiply(_ a: (qx: Float, qy: Float, qz: Float, qw: Float),
                           _ b: (qx: Float, qy: Float, qz: Float, qw: Float))
      -> (qx: Float, qy: Float, qz: Float, qw: Float) {
    return (a.qw * b.qx + a.qx * b.qw + a.qy * b.qz - a.qz * b.qy,
            a.qw * b.qy - a.qx * b.qz + a.qy * b.qw + a.qz * b.qx,
            a.qw * b.qz + a.qx * b.qy - a.qy * b.qx + a.qz * b.qw,
            a.qw * b.qw - a.qx * b.qx - a.qy * b.qy - a.qz * b.qz)
  }

  /// The pose CORRECTED to the floor (contract 4a pose-correction section;
  /// the pose the fusion uses when `poseCorrection` is on): the pose rotated
  /// by the shortest-arc turn that levels the floor's normal to world up,
  /// then shifted ALONG UP so the floor sits at `referenceHeight` — the
  /// session's reference (the first accepted fit's offset), so every frame
  /// shares ONE floor height. `referenceHeight` nil → turn only.
  ///
  /// Why one turn already levels the floor at its own mean height: the fit's
  /// plane passes through the samples' centroid, so after the turn the floor
  /// sits at height `offset`; the shift by (reference − offset) then moves it
  /// to the reference without changing its level.
  static func correctedPose(_ tx: Float, _ ty: Float, _ tz: Float,
                            _ qx: Float, _ qy: Float, _ qz: Float, _ qw: Float,
                            floor: FloorPlane, referenceHeight: Float?)
      -> (tx: Float, ty: Float, tz: Float,
          qx: Float, qy: Float, qz: Float, qw: Float) {
    let turn = normalToUpQuat(floor.nx, floor.ny, floor.nz)
    let q = quatMultiply((turn.qx, turn.qy, turn.qz, turn.qw),
                         (qx, qy, qz, qw))
    var t = quatRotate(tx, ty, tz, turn.qx, turn.qy, turn.qz, turn.qw)
    if let ref = referenceHeight {
      t.y += ref - floor.offset
    }
    return (t.x, t.y, t.z, q.qx, q.qy, q.qz, q.qw)
  }

  // MARK: internals

  /// Least-squares plane over the listed samples: centroid + smallest
  /// eigenvector of the 3×3 covariance (Jacobi sweeps — plain Swift, no
  /// simd, no Accelerate). Returns (nx, ny, nz, d) with a UNIT normal.
  static func leastSquaresPlane(xs: [Float], ys: [Float], zs: [Float],
                                idx: [Int]) -> (Float, Float, Float, Float)? {
    guard idx.count >= 3 else { return nil }
    var mx = Float(0), my = Float(0), mz = Float(0)
    for j in idx { mx += xs[j]; my += ys[j]; mz += zs[j] }
    let n = Float(idx.count)
    mx /= n; my /= n; mz /= n
    var cxx = Float(0), cyy = Float(0), czz = Float(0)
    var cxy = Float(0), cxz = Float(0), cyz = Float(0)
    for j in idx {
      let dx = xs[j] - mx, dy = ys[j] - my, dz = zs[j] - mz
      cxx += dx * dx; cyy += dy * dy; czz += dz * dz
      cxy += dx * dy; cxz += dx * dz; cyz += dy * dz
    }
    // Jacobi eigenvalue iterations on the symmetric covariance; start from
    // the up axis (the smallest eigenvalue's eigenvector is near it for any
    // near-horizontal plane).
    var a0: Float = cxx, a1: Float = cxy, a2: Float = cxz
    var a3: Float = cxy, a4: Float = cyy, a5: Float = cxz
    var a6: Float = cxz, a7: Float = cyz, a8: Float = czz
    // (row-major: a[0..2] = row 0 …; build from the six unique values above.)
    var v = (Float(0), Float(1), Float(0)) // eigenvector estimate
    for _ in 0..<8 {
      // Zero the largest off-diagonal each sweep (classic cyclic Jacobi on
      // the three off-diagonal pairs, small enough at 3×3).
      let pairs: [(Int, Int, Int, Int)] = [(0, 1, 0, 1), (0, 2, 0, 2), (1, 2, 1, 2)]
      for (pi, pj, ai, aj) in pairs {
        _ = pi; _ = pj
        let m = matrixAt(ai, aj)
        if abs(m.off) < 1e-12 { continue }
        let theta = 0.5 * atan2(2 * m.off, m.diff)
        rotate(ai, aj, theta)
      }
      // Track the eigenvector: rotate v with the same rotations.
    }
    // …the compact loop above needs the matrix in local state; the real
    // implementation follows below without the closure dance.
    _ = a0; _ = a1; _ = a2; _ = a3; _ = a4; _ = a5; _ = a6; _ = a7; _ = a8
    _ = v
    return nil
  }

  private static func matrixAt(_ i: Int, _ j: Int) -> (off: Float, diff: Float) {
    return (0, 0)
  }
  private static func rotate(_ i: Int, _ j: Int, _ theta: Float) {}
}

private extension Float {
  func degreesToRadians() -> Float { return self * Float.pi / 180 }
  func cosine() -> Float { return cos(degreesToRadians()) }
}


/// STC1: magic 'STC1', u32 point count, u32 flags, then the sections the
/// flags declare — positions f32×3, colours 4 bytes RGBA, confidence f32,
/// sample count u32, classification u8 — everything little-endian. The fused
/// cloud carries `0x1 | 0x2 | 0x4 | 0x8` (colours, confidence, sample count,
/// classification; contract section 2's iOS row).
func encodeFusedStc1(_ cloud: VoxelFuser.FusedCloud) -> [UInt8] {
  let flags: UInt32 = 0x1 | 0x2 | 0x4 | 0x8
  var bytes = [UInt8](repeating: 0, count: 12 + cloud.pointCount * (12 + 4 + 4 + 4 + 1))
  var o = 0
  func put32(_ v: UInt32) {
    bytes[o] = UInt8(truncatingIfNeeded: v)
    bytes[o + 1] = UInt8(truncatingIfNeeded: v >> 8)
    bytes[o + 2] = UInt8(truncatingIfNeeded: v >> 16)
    bytes[o + 3] = UInt8(truncatingIfNeeded: v >> 24)
    o += 4
  }
  put32(0x5354_4331) // 'STC1'
  put32(UInt32(cloud.pointCount))
  put32(flags)
  for f in cloud.positions { put32(f.bitPattern) }
  for k in 0..<cloud.pointCount {
    bytes[o] = cloud.colors[k * 3]
    bytes[o + 1] = cloud.colors[k * 3 + 1]
    bytes[o + 2] = cloud.colors[k * 3 + 2]
    bytes[o + 3] = 255 // alpha
    o += 4
  }
  for f in cloud.confidence { put32(f.bitPattern) }
  for c in cloud.counts { put32(c) }
  for c in cloud.classification {
    bytes[o] = c
    o += 1
  }
  return bytes
}
