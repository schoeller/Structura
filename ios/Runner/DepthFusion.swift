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
  /// 16 777 216 slots. A `Cell` holds 52 bytes of fields; at 8-byte
  /// alignment its stride is 56, so the full table is ≈ 940 MB — and
  /// `grow()` keeps the OLD table alive while it rehashes into the new
  /// one (a transient ≈ 1.41 GB at the last doubling, on top of the
  /// FusedCloud arrays and the STC1 blob). A scan only reaches the steady
  /// size by actually filling 12 M voxels (the plan's 1066 s corridor take
  /// fused 8.19 M); a short scan never allocates it. NOT MEASURED on a phone
  /// (the layout arithmetic is derived, not compiled).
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
        accumulate(key: Self.pack(ix: Int32(ix), iy: Int32(iy), iz: Int32(iz)),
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
    var lowestFraction: Float = 0.25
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
    let cap = (width / gates.pixelStride) * (height / gates.pixelStride)
    xs.reserveCapacity(cap); ys.reserveCapacity(cap); zs.reserveCapacity(cap)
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

    // 2. The floor candidates: the lowest fraction by world y (sort indices,
    //    not three arrays).
    var order = Array(0..<total)
    order.sort { ys[$0] < ys[$1] }
    let keep = max(gates.minSamples, Int(Float(total) * gates.lowestFraction))
    let cand = Array(order[0..<min(keep, total)])
    let k = cand.count

    // 3. Deterministic triplet search: `tripletTrials` spread triplets of the
    //    candidates, most inliers wins. A floor patch is flat, so plain
    //    triplets find it; the refinement below does the least squares.
    var bestInliers: [Int] = []
    var bestCount = 0
    let trials = min(gates.tripletTrials, max(1, k / 3))
    for t in 0..<trials {
      let i0 = (t * k) / trials
      let i1 = (i0 + k / 3) % k
      let i2 = (i0 + 2 * k / 3) % k
      let p0 = (xs[cand[i0]], ys[cand[i0]], zs[cand[i0]])
      let p1 = (xs[cand[i1]], ys[cand[i1]], zs[cand[i1]])
      let p2 = (xs[cand[i2]], ys[cand[i2]], zs[cand[i2]])
      let ax = p1.0 - p0.0, ay = p1.1 - p0.1, az = p1.2 - p0.2
      let bx = p2.0 - p0.0, by = p2.1 - p0.1, bz = p2.2 - p0.2
      var nx = ay * bz - az * by
      var ny = az * bx - ax * bz
      var nz = ax * by - ay * bx
      let len = (nx * nx + ny * ny + nz * nz).squareRoot()
      if len < 1e-9 { continue } // degenerate triplet
      nx /= len; ny /= len; nz /= len
      let d = nx * p0.0 + ny * p0.1 + nz * p0.2
      var idx: [Int] = []
      for j in 0..<k {
        let px = xs[cand[j]], py = ys[cand[j]], pz = zs[cand[j]]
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
    //    eigenvector of their covariance (through their centroid, so the
    //    plane passes through the mean sample and the correction levels the
    //    floor exactly at its mean height), then the inlier set once more.
    var inliers = bestInliers
    var plane = (Float(0), Float(1), Float(0), Float(0))
    for _ in 0..<max(gates.refinements, 1) {
      guard let p = leastSquaresPlane(xs: xs, ys: ys, zs: zs, idx: inliers)
      else { return nil }
      plane = p
      var next: [Int] = []
      for j in inliers {
        if abs(p.0 * xs[j] + p.1 * ys[j] + p.2 * zs[j] - p.3)
              <= gates.inlierBandMeters {
          next.append(j)
        }
      }
      if next.count < gates.minSamples / 2 { break }
      inliers = next
    }
    var nx = plane.0, ny = plane.1, nz = plane.2, d = plane.3

    // 5. Orient the normal UP and apply the sanity gates.
    if ny < 0 { nx = -nx; ny = -ny; nz = -nz; d = -d }
    let tiltCos = cos(gates.maxTiltDegrees * Float.pi / 180)
    guard ny >= tiltCos else { return nil } // |angle(n, up)| ≤ maxTilt
    let camHeight = nx * tx + ny * ty + nz * tz - d
    guard camHeight >= gates.minCameraHeight,
          camHeight <= gates.maxCameraHeight else { return nil }
    return FloorPlane(nx: nx, ny: ny, nz: nz, offset: d,
                      source: 1, inliers: Int32(inliers.count))
  }

  /// The quaternion of the SHORTEST-ARC rotation taking the unit vector
  /// (ax, ay, az) to world up (0, 1, 0). Degenerate a = −up: a half turn
  /// about X; a ≈ up: identity.
  static func normalToUpQuat(_ ax: Float, _ ay: Float, _ az: Float)
      -> (qx: Float, qy: Float, qz: Float, qw: Float) {
    // axis = a × up = (−az, 0, ax) for up = (0,1,0); w = 1 + a·up = 1 + ay.
    let axisX = -az, axisY = Float(0), axisZ = ax
    let w = 1 + ay
    let axisLen = (axisX * axisX + axisY * axisY + axisZ * axisZ).squareRoot()
    if axisLen < 1e-6 {
      if ay > 0 { return (0, 0, 0, 1) }   // already up
      return (1, 0, 0, 0)                 // pointing down: half turn about X
    }
    // |q|² = |axis|² + w² = 2(1 + a·up) (for unit a, up unit).
    let s = 1 / (axisLen * axisLen + w * w).squareRoot()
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

  /// Hamilton product a ⊗ b (apply b first, then a).
  static func quatMultiply(_ ax: Float, _ ay: Float, _ az: Float, _ aw: Float,
                           _ bx: Float, _ by: Float, _ bz: Float, _ bw: Float)
      -> (qx: Float, qy: Float, qz: Float, qw: Float) {
    return (aw * bx + ax * bw + ay * bz - az * by,
            aw * by - ax * bz + ay * bw + az * bx,
            aw * bz + ax * by - ay * bx + az * bw,
            aw * bw - ax * bx - ay * by - az * bz)
  }

  /// The pose CORRECTED to the floor (contract 4a pose-correction section;
  /// the pose the fusion uses when `poseCorrection` is on): the pose rotated
  /// by the shortest-arc turn that levels the floor's normal to world up,
  /// then shifted ALONG UP so the floor sits at `referenceHeight` — the
  /// session's reference (the first accepted fit's offset), so every frame
  /// shares ONE floor height. `referenceHeight` nil → turn only.
  ///
  /// Why the turn alone already levels the floor at its own mean height:
  /// the fit's plane passes through the samples' centroid, so after the turn
  /// the floor sits at height `offset`; the shift by (reference − offset)
  /// then moves it to the reference without changing its level. Proof: for a
  /// floor point p, dot(up, R·p + t') = dot(Rᵀup, p) + t' = dot(n, p) + t'
  /// = offset + (reference − offset) = reference.
  static func correctedPose(_ tx: Float, _ ty: Float, _ tz: Float,
                            _ qx: Float, _ qy: Float, _ qz: Float, _ qw: Float,
                            floor: FloorPlane, referenceHeight: Float?)
      -> (tx: Float, ty: Float, tz: Float,
          qx: Float, qy: Float, qz: Float, qw: Float) {
    let turn = normalToUpQuat(floor.nx, floor.ny, floor.nz)
    let q = quatMultiply(turn.qx, turn.qy, turn.qz, turn.qw, qx, qy, qz, qw)
    var t = quatRotate(tx, ty, tz, turn.qx, turn.qy, turn.qz, turn.qw)
    if let ref = referenceHeight {
      t.y += ref - floor.offset
    }
    return (t.x, t.y, t.z, q.qx, q.qy, q.qz, q.qw)
  }

  // MARK: internals

  /// Least-squares plane over the listed samples: the plane through their
  /// centroid whose normal is the covariance's SMALLEST-eigenvalue
  /// eigenvector. Plain Swift — no simd, no Accelerate: the eigenvector
  /// comes from inverse iteration, each step a 3×3 solve by Cramer's rule.
  /// Deterministic. Returns (nx, ny, nz, d), UNIT normal through the
  /// centroid.
  static func leastSquaresPlane(xs: [Float], ys: [Float], zs: [Float],
                                idx: [Int]) -> (Float, Float, Float, Float)? {
    let m = idx.count
    guard m >= 3 else { return nil }
    var mx = Float(0), my = Float(0), mz = Float(0)
    for j in idx { mx += xs[j]; my += ys[j]; mz += zs[j] }
    let nf = Float(m)
    mx /= nf; my /= nf; mz /= nf
    var c00 = Float(0), c01 = Float(0), c02 = Float(0)
    var c11 = Float(0), c12 = Float(0), c22 = Float(0)
    for j in idx {
      let dx = xs[j] - mx, dy = ys[j] - my, dz = zs[j] - mz
      c00 += dx * dx; c11 += dy * dy; c22 += dz * dz
      c01 += dx * dy; c02 += dx * dz; c12 += dy * dz
    }
    // A = covariance (symmetric), eigenvalues λ1 ≥ λ2 ≥ λ3 ≥ 0. Inverse
    // iteration on (A − μI)⁻¹ converges to the eigenvalue NEAREST μ. With
    // the shift at the trace the nearest would be λ1 (distance λ2+λ3, the
    // smallest of λ2+λ3, λ1+λ3, λ1+λ2) — an IN-PLANE direction, wrong end.
    // With μ = −s the distances are λi + s, smallest for λ3: the iteration
    // converges to the plane NORMAL, and A − μI = A + s·I is positive
    // definite (det = Π(λi + s) ≥ s³), so the solve never degenerates — an
    // exactly planar patch (λ3 = 0) is fine too. Convergence per step is
    // (λ3+s)/(λ2+s) ≈ 0.2 for a floor patch (λ1 ≈ λ2 ≈ trace/2, λ3 ≈ 0,
    // s = 0.1·trace + 1e-3); 8 steps leave a ≲1e-6 direction error.
    let shift = 0.1 * (c00 + c11 + c22) + 1e-3
    var vx = Float(0), vy = Float(1), vz = Float(0) // start at world up
    for _ in 0..<8 {
      let b0 = vx, b1 = vy, b2 = vz
      let a00 = c00 + shift, a11 = c11 + shift, a22 = c22 + shift
      // det of [[a00,c01,c02],[c01,a11,c12],[c02,c12,a22]]
      let det = a00 * (a11 * a22 - c12 * c12)
              - c01 * (c01 * a22 - c12 * c02)
              + c02 * (c01 * c12 - a11 * c02)
      guard abs(det) > 1e-20 else { break }
      // w = adj(A−μI)·b (transpose of the cofactor matrix, symmetric A).
      let w0 = ((a11 * a22 - c12 * c12) * b0
              + (c12 * c02 - c01 * a22) * b1
              + (c01 * c12 - c02 * a11) * b2) / det
      let w1 = ((c12 * c02 - c01 * a22) * b0
              + (a00 * a22 - c02 * c02) * b1
              + (c02 * c01 - a00 * c12) * b2) / det
      let w2 = ((c01 * c12 - c02 * a11) * b0
              + (c02 * c01 - a00 * c12) * b1
              + (a00 * a11 - c01 * c01) * b2) / det
      let wl = (w0 * w0 + w1 * w1 + w2 * w2).squareRoot()
      guard wl > 0, wl.isFinite else { break }
      vx = w0 / wl; vy = w1 / wl; vz = w2 / wl
    }
    // Length re-check after the loop (the break paths leave the start
    // vector, which is already unit).
    let nl = (vx * vx + vy * vy + vz * vz).squareRoot()
    guard nl > 1e-9 else { return nil }
    vx /= nl; vy /= nl; vz /= nl
    let d = vx * mx + vy * my + vz * mz
    return (vx, vy, vz, d)
  }
}



// MARK: Point classes (I-4, plan R7, contract section 3)
//
// Every fused point gets the class of the NEAREST scene-reconstruction mesh
// face centroid within 0.10 m (contract section 3, the iOS row: "the nearest
// face of ARKit's scene reconstruction mesh, by face centroid, within
// 0.10 m; else 0"). This file holds the PURE part — centroids, classes and
// points in, one u8 per point out. The plugin reads the per-face
// classifications out of ARKit's mesh geometry and the anchors' world
// transforms on the main thread at finish and hands plain values over.
//
// The raw values are ARMeshClassification's NS_ENUM integers (READ from the
// SDK header ARMeshGeometry.h — raw 0–7 in order none/wall/floor/ceiling/
// table/seat/window/door, so raw 6 is .window and raw 7 is .door — cross-
// checked against the ARKit XR plug-in's documented raw values Floor=2,
// Ceiling=3, Table=4, Seat=5; NOT MEASURED on a device — classification
// needs a LiDAR phone):

/// One mesh face's WORLD-frame centroid and its raw `ARMeshClassification`
/// value (the plugin reads the rawValue straight out of the geometry's
/// `classification` source: one byte per face, Apple's documented layout —
/// see `rawFaceClass` below).
struct MeshFaceClass {
  var cx: Float
  var cy: Float
  var cz: Float
  /// ARMeshClassification rawValue (see the table above).
  var arClass: Int32

  /// The raw class of ONE face, read from the classification source's raw
  /// bytes: ONE `UInt8` at `faceIndex * stride`. Apple's page for
  /// `ARMeshGeometry.classification` ("Classification for each face in the
  /// mesh") reads it exactly this way; the earlier `Int64` read assumed 8
  /// bytes per face and mis-read this layout. NOT MEASURED: the stride and
  /// format a phone really reports (no phone has reported a layout that is
  /// not one 1-byte component per vector yet) — such a layout returns nil
  /// and the caller skips that one face; a foreign layout fails every face
  /// of the anchor alike, each only after its centroid is computed.
  static func rawFaceClass(_ base: UnsafeRawPointer, faceIndex: Int,
                           bytesPerComponent: Int, componentsPerVector: Int,
                           stride: Int) -> UInt8? {
    guard bytesPerComponent == 1, componentsPerVector == 1 else { return nil }
    return base.load(fromByteOffset: faceIndex * stride, as: UInt8.self)
  }
}

enum PointClassifier {

  /// ARMeshClassification raw value → the contract section 3 code: `.none`
  /// → 0, floor → 2 (the LAS ground code), wall → 32, ceiling → 33,
  /// door → 34, window → 35, table and seat → 38 (furniture). Any other
  /// value — `.none` IS 0, and a class a future OS adds has no contract
  /// code — maps to 0, the contract's "no face within 0.10 m" answer.
  static func contractCode(forARClass c: Int32) -> UInt8 {
    switch c {
    case 0: return 0      // .none
    case 2: return 2      // .floor    → LAS ground
    case 1: return 32     // .wall
    case 3: return 33     // .ceiling
    case 6: return 35     // .window
    case 7: return 34     // .door
    case 4, 5: return 38  // .table, .seat → furniture
    default: return 0
    }
  }

  /// The class of every point: the contract code of the nearest face
  /// centroid within `radius` metres (the contract's 0.10), else 0. Ties
  /// keep the first-seen face (deterministic: the faces arrive in the
  /// plugin's anchor iteration order).
  ///
  /// Complexity: building the uniform grid over the centroids is O(faces).
  /// Each point then scans only the 27 grid cells around its own cell —
  /// with the cell edge equal to `radius` no centroid within `radius` can
  /// lie outside them — so the classify step is O(points × 27 × faces per
  /// cell), near linear while the buckets stay small. NOT MEASURED on a
  /// phone (the plan's figures come from an oracle on an iOS take).
  static func classify(points: [(Float, Float, Float)],
                       faces: [MeshFaceClass],
                       radius: Float) -> [UInt8] {
    var codes = [UInt8](repeating: 0, count: points.count)
    if faces.isEmpty || points.isEmpty { return codes }
    let faceCodes = faces.map { contractCode(forARClass: $0.arClass) }
    // Uniform grid: cell (floor(coord / radius)) per axis, packed like the
    // fuser's voxel keys (21 bits per axis, biased +1; ±104 km at 0.10 m
    // cells — beyond any scan, and an out-of-range face is skipped).
    var grid: [UInt64: [Int]] = [:]
    grid.reserveCapacity(faces.count)
    let inv = 1 / max(radius, 1e-6)
    for (i, f) in faces.enumerated() {
      let ix = (Double(f.cx) * Double(inv)).rounded(.down)
      let iy = (Double(f.cy) * Double(inv)).rounded(.down)
      let iz = (Double(f.cz) * Double(inv)).rounded(.down)
      if abs(ix) > 1_048_575 || abs(iy) > 1_048_575 || abs(iz) > 1_048_575 { continue }
      let key = Self.cellKey(ix: Int32(ix), iy: Int32(iy), iz: Int32(iz))
      grid[key, default: []].append(i)
    }
    let r2 = radius * radius
    for (p, pt) in points.enumerated() {
      let cx = (Double(pt.0) * Double(inv)).rounded(.down)
      let cy = (Double(pt.1) * Double(inv)).rounded(.down)
      let cz = (Double(pt.2) * Double(inv)).rounded(.down)
      guard abs(cx) <= 1_048_574, abs(cy) <= 1_048_574, abs(cz) <= 1_048_574 else { continue }
      var bestD2 = r2
      var bestCode: UInt8 = 0
      for dx in -1...1 {
        for dy in -1...1 {
          for dz in -1...1 {
            guard let bucket = grid[Self.cellKey(ix: Int32(cx) + Int32(dx),
                                                iy: Int32(cy) + Int32(dy),
                                                iz: Int32(cz) + Int32(dz))]
            else { continue }
            for i in bucket {
              let f = faces[i]
              let ex = f.cx - pt.0, ey = f.cy - pt.1, ez = f.cz - pt.2
              let d2 = ex * ex + ey * ey + ez * ez
              if d2 <= bestD2 { bestD2 = d2; bestCode = faceCodes[i] }
            }
          }
        }
      }
      codes[p] = bestCode
    }
    return codes
  }

  /// Three biased 21-bit cell indices → one 63-bit key, biased +1 (the same
  /// packing `VoxelFuser.pack` uses; a cell key of 0 is impossible).
  private static func cellKey(ix: Int32, iy: Int32, iz: Int32) -> UInt64 {
    let bias: Int32 = 1 << 20
    let bx = UInt64(UInt32(bitPattern: ix + bias) & 0x1F_FFFF)
    let by = UInt64(UInt32(bitPattern: iy + bias) & 0x1F_FFFF)
    let bz = UInt64(UInt32(bitPattern: iz + bias) & 0x1F_FFFF)
    return ((bx << 42) | (by << 21) | bz) + 1
  }
}



// MARK: STC1 blob (CONTRACT v2 section 2)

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
