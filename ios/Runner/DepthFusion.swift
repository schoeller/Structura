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
