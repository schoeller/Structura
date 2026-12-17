import Foundation

// CI HARNESS for the iPhone STR1 frame recorder (macOS command-line program).
//
// Compiled WITHOUT Xcode by the CI step:
//   swiftc -O ios/Runner/FrameRecorder.swift ios/Runner/frame_recorder_harness/main.swift -o harness
//   ./harness out/rec.str1
//
// It drives ONLY the pure encoder in FrameRecorder.swift (no ARKit/UIKit —
// that extraction lives in the plugin) and writes a tiny VERSION 6 recording
// with 3 synthetic frames (depth 64×48, camera Y 96×54 / chroma 48×27):
//   frame 1: a light section (flag hasLight = 1),
//   frame 2: a light section AND a second depth section (flags 1, 0, 1),
//   frame 3: all three version 6 flags 0.
// After writing, the harness reads the file back AS BYTES and asserts what it
// can without a reader: magic, version 6, three frame blocks, and each flag
// byte exactly where the contract 4a layout puts it. Any mismatch calls
// harnessFail (exit status 1; CI fails the step). The produced file is then
// read by the Android Kotlin `RecordingReader` in a JVM test — byte-exact
// format verification.
// NOT part of the Xcode Runner target (top-level code would clash with
// AppDelegate's @main).

func harnessFail(_ msg: String) -> Never {
  FileHandle.standardError.write(Data("harness FAILED: \(msg)\n".utf8))
  exit(1)
}

guard CommandLine.arguments.count >= 2 else {
  harnessFail("usage: harness <output .str1 path>")
}
let targetPath = CommandLine.arguments[1]
let dir = (targetPath as NSString).deletingLastPathComponent
let recordDir = dir.isEmpty ? "." : dir

// The recorder always names its file frames.str1 inside the record dir
// (Android contract); if the caller asked for another path we move the
// closed recording there below.
let settings = Str1Settings(
  modeLabel: "room", voxelSizeMeters: 0.03, minDepthMeters: 0.2,
  maxDepthMeters: 8.0, maxWeight: 25, hardVoxelCap: 1_500_000,
  depthStepPixels: 2, minConfidence: 0, incidenceEnabled: true,
  minIncidenceCos: 0.15, edgeDrop: false, edgeWeight: 0.5,
  voxelCenter: false, liveSnapshotFrames: 30, edgeThresholdRelative: 0.02,
  edgeThresholdMinMeters: 0.006, missingConfidenceWeight: 0.5,
  rejectStalePoseDepthPairs: true, confidenceSoft: false,
  confidenceSoftExponent: 1.0, confidenceSoftFloor: 0.05,
  distanceWeightEnabled: false, distanceWeightStartMeters: 0,
  distanceWeightEndMeters: 0, distanceWeightFloor: 0)

// The contract 4b header JSON the harness writes (the plugin builds its own
// from the start arguments; the key set is the same).
let headerJson = "{\"fusion\":\"voxel-mean\",\"voxelSize\":0.01,\"voxelCap\":1000,"
    + "\"confidenceWeight\":\"none\",\"poseCorrection\":true,"
    + "\"smoothedDepth\":true,\"imageMinIntervalMs\":100}"

guard let recorder = FrameRecorder(directory: recordDir, settings: settings,
                                   headerJson: headerJson) else {
  harnessFail("could not open the recording in \(recordDir)")
}

let depthW = 64
let depthH = 48
let yW = 96
let yH = 54
let cW = yW / 2 // 48
let cH = yH / 2 // 27

func syntheticFrame(id: Int64, tracking: Int32,
                    confidence: [UInt8]?,
                    cpuIntrinsics: IntrinsicsRecord?,
                    uvGrid: [Float]?) -> FramePacketRecord {
  // Depth: DEPTH16 mm, little-endian, tight rows (2*W per row), 0 = invalid.
  // A few known invalid pixels (0) exercise the Android min-depth gate.
  var depth = [UInt8](repeating: 0, count: depthW * depthH * 2)
  for v in 0..<depthH {
    for u in 0..<depthW {
      let mm: UInt16 = (u == 0 && v == 0) ? 0 : UInt16(500 + (u * 7 + v * 11) % 4000)
      let o = (v * depthW + u) * 2
      depth[o] = UInt8(mm & 0xFF)
      depth[o + 1] = UInt8(mm >> 8)
    }
  }
  // Camera planes: deterministic byte patterns.
  var yPlane = [UInt8](repeating: 0, count: yW * yH)
  for j in 0..<yH {
    for i in 0..<yW { yPlane[j * yW + i] = UInt8((i * 3 + j * 5) % 256) }
  }
  var uPlane = [UInt8](repeating: 0, count: cW * cH)
  var vPlane = [UInt8](repeating: 0, count: cW * cH)
  for j in 0..<cH {
    for i in 0..<cW {
      uPlane[j * cW + i] = UInt8((i + j) % 256)
      vPlane[j * cW + i] = UInt8((i * 2 + j) % 256)
    }
  }
  var pose = FramePoseRecord.make(
    translation: (0.1 * Float(id), 1.2, -1.5 * Float(id)),
    r00: 1, r01: 0, r02: 0,
    r10: 0, r11: 1, r12: 0,
    r20: 0, r21: 0, r22: 1) // identity rotation → q = (0,0,0,1)
  if id == 2 {
    // 90° rotation about Y (row-major [0,0,1; 0,1,0; -1,0,0]) → the reader's
    // FramePose must rotate vectors by a quarter turn (q = (0, √½, 0, √½)).
    pose = FramePoseRecord.make(
      translation: (0.2, 1.2, -3.0),
      r00: 0, r01: 0, r02: 1,
      r10: 0, r11: 1, r12: 0,
      r20: -1, r21: 0, r22: 0)
  }
  let ts = id * 33_333_333 + 12345
  return FramePacketRecord(
    packetId: id,
    frameTimestampNanos: ts,
    depthTimestampNanos: ts,
    cameraTimestampNanos: ts,
    trackingState: tracking,
    pose: pose,
    depthIntrinsics: IntrinsicsRecord(fx: 180, fy: 180, cx: 32, cy: 24,
                                      width: Int32(depthW), height: Int32(depthH)),
    cpuIntrinsics: cpuIntrinsics,
    depth16: depth,
    depthWidth: Int32(depthW),
    depthHeight: Int32(depthH),
    depthRowStride: Int32(depthW * 2),
    confidence: confidence,
    confidenceRowStride: confidence == nil ? 0 : Int32(depthW),
    cameraYuv: FrameYuvRecord.tight(y: yPlane, u: uPlane, v: vPlane,
                                    width: Int32(yW), height: Int32(yH)),
    depthToCameraPixels: uvGrid,
    light: nil,
    poseCorrection: nil,
    depth2: nil)
}

func makeConfidence() -> [UInt8] {
  var conf = [UInt8](repeating: 0, count: depthW * depthH)
  for j in 0..<depthH {
    for i in 0..<depthW { conf[j * depthW + i] = UInt8((i + 2 * j) % 256) }
  }
  return conf
}

func makeUvGrid() -> [Float] {
  var uv = [Float](repeating: 0, count: depthW * depthH * 2)
  for v in 0..<depthH {
    for u in 0..<depthW {
      let o = (v * depthW + u) * 2
      uv[o] = Float(u) * 1.5
      uv[o + 1] = Float(v) * 1.125
    }
  }
  return uv
}

// The light section values of frames 1 and 2 (plain values, lightMode 1).
let light1 = Str1LightRecord(ambientIntensity: 950.5, colorTemperature: 4980.0,
                             exposureNanos: 8333, exposureOffset: 1.25)

// The second depth map of frame 2: 32×24, tight rows, known millimetres.
let d2W = 32
let d2H = 24
var d2Data = [UInt8](repeating: 0, count: d2W * d2H * 2)
for v in 0..<d2H {
  for u in 0..<d2W {
    let mm: UInt16 = (u == 3 && v == 3) ? 0 : UInt16(300 + (u * 13 + v * 5) % 2000)
    let o = (v * d2W + u) * 2
    d2Data[o] = UInt8(mm & 0xFF)
    d2Data[o + 1] = UInt8(mm >> 8)
  }
}

// Frame 1: every optional v4 section present (confidence exercises the branch
// Android's LiDAR path uses; iOS itself always omits it) + a light section.
// Frame 2: no confidence (the ALWAYS-iOS shape) + a light section + the
// second depth section.
// Frame 3: no cpuIntrinsics, no uv grid, trackingState = 1 (PAUSED), all
// three version 6 flags 0 — exercises the absent branches and a non-zero
// tracking field.
var frame1 = syntheticFrame(id: 1, tracking: 0, confidence: makeConfidence(),
                            cpuIntrinsics: IntrinsicsRecord(fx: 60, fy: 60, cx: 48, cy: 27,
                                                            width: Int32(yW), height: Int32(yH)),
                            uvGrid: makeUvGrid())
frame1.light = light1
var frame2 = syntheticFrame(id: 2, tracking: 0, confidence: nil,
                            cpuIntrinsics: IntrinsicsRecord(fx: 60, fy: 60, cx: 48, cy: 27,
                                                            width: Int32(yW), height: Int32(yH)),
                            uvGrid: makeUvGrid())
frame2.light = light1
frame2.depth2 = Str1Depth2Record(width: Int32(d2W), height: Int32(d2H),
                                 rowStride: Int32(d2W * 2),
                                 fx: 200, fy: 200, cx: 16, cy: 12,
                                 data: d2Data)
let frame3 = syntheticFrame(id: 3, tracking: 1, confidence: nil,
                            cpuIntrinsics: nil, uvGrid: nil)

for frame in [frame1, frame2, frame3] {
  do {
    try recorder.append(frame)
  } catch {
    harnessFail("append frame \(frame.packetId): \(error)")
  }
}

guard let closedPath = recorder.close() else {
  harnessFail("close: \(recorder.lastError ?? "unknown error")")
}

// Honour the requested output path (the recorder names the file frames.str1).
var finalPath = closedPath
if (closedPath as NSString).lastPathComponent != (targetPath as NSString).lastPathComponent {
  let fm = FileManager.default
  if fm.fileExists(atPath: targetPath) {
    try? fm.removeItem(atPath: targetPath)
  }
  do {
    try fm.moveItem(atPath: closedPath, toPath: targetPath)
    finalPath = targetPath
  } catch {
    harnessFail("move \(closedPath) → \(targetPath): \(error)")
  }
}

// ── read the file back as raw bytes and assert the version 6 layout ──
guard let fileData = FileManager.default.contents(atPath: finalPath) else {
  harnessFail("cannot read back \(finalPath)")
}
let b = [UInt8](fileData)

func u32at(_ o: Int) -> UInt32 {
  UInt32(b[o]) | (UInt32(b[o + 1]) << 8) | (UInt32(b[o + 2]) << 16) | (UInt32(b[o + 3]) << 24)
}
func i32at(_ o: Int) -> Int32 { Int32(bitPattern: u32at(o)) }
func f32at(_ o: Int) -> Float { Float(bitPattern: u32at(o)) }

guard b.count >= 12 else { harnessFail("file \(b.count) bytes, shorter than header+footer") }
guard u32at(0) == Str1Format.magic else {
  harnessFail("magic 0x\(String(u32at(0), radix: 16)) is not STR1")
}
guard u32at(4) == 6 else { harnessFail("version \(u32at(4)) != 6") }

// Settings block: i32 length word, then that many bytes (no reserved word).
var o = 8
let settingsLen = Int(i32at(o))
guard settingsLen > 0, o + 4 + settingsLen <= b.count else {
  harnessFail("settings length \(settingsLen) runs past EOF")
}
o += 4 + settingsLen

// Contract 4b: i32 jsonByteLength, then that many bytes of UTF-8 JSON.
let jsonLen = Int(i32at(o))
guard jsonLen > 0, o + 4 + jsonLen <= b.count else {
  harnessFail("header json length \(jsonLen) runs past EOF")
}
o += 4
guard String(bytes: b[o..<(o + jsonLen)], encoding: .utf8) == headerJson else {
  harnessFail("header json bytes do not round-trip")
}
o += jsonLen

// The three frame blocks; each is i32 blockLen, i32 reserved, block, i64 CRC.
for frameIndex in 1...3 {
  guard o + 8 <= b.count else { harnessFail("frame \(frameIndex): block header past EOF") }
  let blockLen = Int(i32at(o))
  let reserved = i32at(o + 4)
  guard reserved == 0 else { harnessFail("frame \(frameIndex): reserved word \(reserved) != 0") }
  var p = o + 8 // block payload start
  let payloadEnd = p + blockLen
  guard blockLen >= 3, payloadEnd + 8 <= b.count else {
    harnessFail("frame \(frameIndex): block of \(blockLen) bytes runs past EOF")
  }
  // Walk the version 4 fields in the encoder's order (sizes, not values —
  // the values belong to the Android reader's JVM test).
  p += 8 * 4 // packetId, frameTs, depthTs, cameraTs (i64 each)
  p += 4     // trackingState (i32)
  p += 7 * 4 // pose (f32×7)
  p += 4 * 4 // depthIntrinsics fx,fy,cx,cy
  p += 4 * 2 // depthWidth, depthHeight
  let hasCpu = b[p]; p += 1
  if hasCpu == 1 { p += 6 * 4 } // fx,fy,cx,cy + w + h
  let dw = Int(i32at(p)); p += 4
  let dh = Int(i32at(p)); p += 4
  let dStride = Int(i32at(p)); p += 4
  let dUsed = Int(i32at(p)); p += 4
  guard dUsed == dStride * (dh - 1) + 2 * dw, dUsed >= 0 else {
    harnessFail("frame \(frameIndex): depth usedBytes \(dUsed) inconsistent")
  }
  p += dUsed
  let hasConf = b[p]; p += 1
  if hasConf == 1 {
    let cUsed = Int(i32at(p + 4))
    guard cUsed >= 0 else { harnessFail("frame \(frameIndex): negative confidence length") }
    p += 8 + cUsed
  }
  let hasYuv = b[p]; p += 1
  if hasYuv == 1 {
    let yUsed = Int(i32at(p + 32))
    let uUsed = Int(i32at(p + 36))
    let vUsed = Int(i32at(p + 40))
    guard yUsed >= 0, uUsed >= 0, vUsed >= 0 else {
      harnessFail("frame \(frameIndex): negative yuv length")
    }
    p += 44 + yUsed + uUsed + vUsed
  }
  let hasUv = b[p]; p += 1
  if hasUv == 1 {
    let floatCount = Int(i32at(p))
    guard floatCount >= 0 else { harnessFail("frame \(frameIndex): negative uv grid") }
    p += 4 + floatCount * 4
  }
  // VERSION 6 (contract 4a): three sequential sections, each introduced by
  // its own flag byte AFTER the last existing section (the depth-to-camera
  // table): u8 hasLight [1: 52 bytes], u8 hasPoseFix [1: 52 bytes],
  // u8 hasDepth2 [1: i32 w, i32 h, i32 rowStride, i32 usedBytes, 4×f32
  // intrinsics, data]. The flag bytes are adjacent only when sections are
  // absent.
  guard p + 3 <= payloadEnd else {
    harnessFail("frame \(frameIndex): no room for the three flag bytes")
  }
  let expected: (UInt8, UInt8, UInt8)
  switch frameIndex {
  case 1: expected = (1, 0, 0)
  case 2: expected = (1, 0, 1)
  default: expected = (0, 0, 0)
  }
  let hasLight = b[p]; p += 1
  guard hasLight == expected.0 else {
    harnessFail("frame \(frameIndex): hasLight \(hasLight) != \(expected.0)")
  }
  if hasLight == 1 {
    // Light section: 52 bytes. Fixed offsets: lightMode i32 @0,
    // ambientIntensity f32 @4, colorTemperature f32 @8, rgbCorrection f32×3
    // @12, exposureNanos i64 @24, exposureOffset f32 @32, sensitivityIso i32
    // @36, awbMode i32 @40, neutralColorPoint f32×2 @44.
    guard i32at(p) == 1 else {
      harnessFail("frame \(frameIndex): lightMode \(i32at(p)) != 1")
    }
    guard f32at(p + 12) == 1.0, f32at(p + 16) == 1.0, f32at(p + 20) == 1.0 else {
      harnessFail("frame \(frameIndex): rgbCorrection is not 1,1,1")
    }
    guard i32at(p + 36) == 0, i32at(p + 40) == -1 else {
      harnessFail("frame \(frameIndex): sensitivityIso/awbMode are not 0/-1")
    }
    p += 52
  }
  let hasPoseFix = b[p]; p += 1
  guard hasPoseFix == expected.1 else {
    harnessFail("frame \(frameIndex): hasPoseFix \(hasPoseFix) != \(expected.1)")
  }
  if hasPoseFix == 1 { p += 52 } // pose-correction section (flag 0 in this harness)
  let hasDepth2 = b[p]; p += 1
  guard hasDepth2 == expected.2 else {
    harnessFail("frame \(frameIndex): hasDepth2 \(hasDepth2) != \(expected.2)")
  }
  if hasDepth2 == 1 {
    let w2 = Int(i32at(p))
    let h2 = Int(i32at(p + 4))
    let rs2 = Int(i32at(p + 8))
    let used2 = Int(i32at(p + 12))
    guard used2 == rs2 * (h2 - 1) + 2 * w2, used2 >= 0 else {
      harnessFail("frame \(frameIndex): depth2 usedBytes \(used2) inconsistent")
    }
    p += 32 + used2
  }
  guard p == payloadEnd else {
    harnessFail("frame \(frameIndex): walked to \(p), block ends at \(payloadEnd)")
  }
  o = payloadEnd + 8 // skip the CRC slot
}
guard o + 4 == b.count, u32at(o) == Str1Format.footer else {
  harnessFail("no clean footer at byte \(o) (file is \(b.count) bytes)")
}

print("framesWritten=\(recorder.stats.framesWritten)")
print("bytesWritten=\(recorder.stats.bytesWritten)")
print("complete=\(recorder.stats.complete)")
print("path=\(finalPath)")
print("harness version-6 byte assertions: OK")

// ── fusion unit tests (I-2): drive VoxelFuser with synthetic frames ──
// The fuser is pure Swift (Foundation only), so the same macOS binary that
// exercised the encoder exercises the fusion maths: voxel means, confidence,
// colour, the cap, the depth window, the quaternion unprojection and the
// STC1 bytes of the fused cloud. Every check is exact within 1e-6.
do {
  func approx(_ a: Float, _ b: Float, _ eps: Float = 1e-5) -> Bool { abs(a - b) <= eps }

  // 1) One voxel out of 16 identical samples: identity pose, camera at the
  //    origin, all depth z = 1. The principal point sits OUTSIDE the map
  //    (cx = −0.5, cy = 3.5) so every ray lands at strictly positive x AND y
  //    (px ∈ [0.005, 0.035]) — floor() would otherwise split the bundle at
  //    zero (floor(−ε) = −1) — and all 16 samples collapse into the single
  //    voxel containing them. The MEAN is exactly (0.02, 0.02, −1).
  let fuser1 = VoxelFuser(config: VoxelFuser.Config(
    voxelSize: 0.1, voxelCap: 1000, minDepth: 0.2, maxDepth: 8.0))
  let w4 = 4, h4 = 4
  let flatDepth = [Float](repeating: 1.0, count: w4 * h4)
  fuser1.addFrame(depth: flatDepth, width: w4, height: h4,
                  fx: 100, fy: 100, cx: -0.5, cy: 3.5,
                  tx: 0, ty: 0, tz: 0, qx: 0, qy: 0, qz: 0, qw: 1,
                  confidence: nil,
                  colourAt: { _, _, _ in (10, 20, 30) })
  let c1 = fuser1.finish()
  guard c1.pointCount == 1, c1.positions.count == 3,
        approx(c1.positions[0], 0.02), approx(c1.positions[1], 0.02),
        approx(c1.positions[2], -1) else {
    harnessFail("fusion 1: mean of 16 samples at z=1 is \(c1.positions), want [0.02,0.02,-1]")
  }
  guard c1.counts == [16] else {
    harnessFail("fusion 1: counts \(c1.counts), want [16]")
  }
  guard c1.colors == [10, 20, 30] else {
    harnessFail("fusion 1: colours \(c1.colors), want [10,20,30]")
  }
  guard c1.confidence.count == 1, approx(c1.confidence[0], 1.0) else {
    harnessFail("fusion 1: confidence \(c1.confidence), want [1.0] (no confidence map)")
  }
  guard c1.classification == [0] else {
    harnessFail("fusion 1: classification \(c1.classification), want [0] until I-4")
  }
  guard fuser1.stats.framesFused == 1, fuser1.stats.samples == 16,
        fuser1.stats.voxels == 1, fuser1.stats.refusedVoxels == 0 else {
    harnessFail("fusion 1: stats \(fuser1.stats)")
  }

  // 2) A translated frame lands in a DIFFERENT voxel: the second frame's
  //    camera sits at z = +0.5, so its samples are at z = −0.5 → voxels = 2,
  //    and finish() is non-destructive (called twice).
  let fuser2 = VoxelFuser(config: VoxelFuser.Config(
    voxelSize: 0.1, voxelCap: 1000, minDepth: 0.2, maxDepth: 8.0))
  fuser2.addFrame(depth: flatDepth, width: w4, height: h4,
                  fx: 100, fy: 100, cx: -0.5, cy: 3.5,
                  tx: 0, ty: 0, tz: 0, qx: 0, qy: 0, qz: 0, qw: 1,
                  confidence: nil, colourAt: { _, _, _ in (0, 0, 0) })
  fuser2.addFrame(depth: flatDepth, width: w4, height: h4,
                  fx: 100, fy: 100, cx: -0.5, cy: 3.5,
                  tx: 0, ty: 0, tz: 0.5, qx: 0, qy: 0, qz: 0, qw: 1,
                  confidence: nil, colourAt: { _, _, _ in (0, 0, 0) })
  let c2 = fuser2.finish()
  guard c2.pointCount == 2, fuser2.stats.voxels == 2, c2.counts == [16, 16] else {
    harnessFail("fusion 2: \(c2.pointCount) points, voxels \(fuser2.stats.voxels), counts \(c2.counts)")
  }
  // The z = −0.5 voxel keeps accumulating: two calls, no mutation.
  _ = fuser2.finish()
  guard fuser2.stats.voxels == 2 else {
    harnessFail("fusion 2: finish() mutated the fuser (voxels \(fuser2.stats.voxels))")
  }

  // 3) The quaternion unprojection, exact: one pixel dead-centre (px = py = 0)
  //    at z = 1 → camera-space (0, 0, −1); rotated 90° about Y
  //    (q = (0, √½, 0, √½)) that lands at world (−1, 0, 0).
  // √½ through the protocol method (`squareRoot`), not a module function:
  // the harness compiles on macOS AND the Runner on iOS with one spelling.
  let q = Float(0.5).squareRoot()
  let p = VoxelFuser.unproject(u: 2, v: 2, z: 1, fx: 1, fy: 1, cx: 2, cy: 2,
                               tx: 0, ty: 0, tz: 0, qx: 0, qy: q, qz: 0, qw: q)
  guard approx(p.0, -1, 1e-6), approx(p.1, 0, 1e-6), approx(p.2, 0, 1e-6) else {
    harnessFail("fusion 3: 90°-about-Y unproject is \(p), want (-1, 0, 0)")
  }

  // 4) One voxel per pixel: fx = fy = 1, principal point at the map centre,
  //    voxelSize 1 → every pixel is its own voxel (px = u − 1.5 takes four
  //    integer-bucket values, py likewise); the confidence map (0/1/2) comes
  //    back as per-voxel confidence conf/2.
  let fuser4 = VoxelFuser(config: VoxelFuser.Config(
    voxelSize: 1.0, voxelCap: 1000, minDepth: 0.2, maxDepth: 8.0))
  var conf4 = [UInt8](repeating: 0, count: w4 * h4)
  for v in 0..<h4 { for u in 0..<w4 { conf4[v * w4 + u] = UInt8((u + v) % 3) } }
  fuser4.addFrame(depth: flatDepth, width: w4, height: h4,
                  fx: 1, fy: 1, cx: 1.5, cy: 1.5,
                  tx: 0, ty: 0, tz: 0, qx: 0, qy: 0, qz: 0, qw: 1,
                  confidence: conf4, colourAt: { _, _, _ in (0, 0, 0) })
  let c4 = fuser4.finish()
  guard c4.pointCount == 16 else {
    harnessFail("fusion 4: \(c4.pointCount) points, want 16 (one voxel per pixel)")
  }
  // Mean confidence over all 16 samples: Σ(u+v)%3 over the 4×4 grid is 15
  // (rows sum 3,4,5,3), each confidence is value/2 → exact 15/2/16 = 0.46875.
  let mean4 = c4.confidence.reduce(Float(0), +) / Float(c4.pointCount)
  guard approx(mean4, 15.0 / 32.0, 1e-4) else {
    harnessFail("fusion 4: mean confidence \(mean4), want \(15.0 / 32.0)")
  }

  // 5) The depth window drops samples: everything at z = 9 (> maxDepth 8)
  //    → 0 samples, 0 voxels.
  let fuser5 = VoxelFuser(config: VoxelFuser.Config(
    voxelSize: 0.1, voxelCap: 1000, minDepth: 0.2, maxDepth: 8.0))
  let far = [Float](repeating: 9.0, count: w4 * h4)
  fuser5.addFrame(depth: far, width: w4, height: h4,
                  fx: 100, fy: 100, cx: -0.5, cy: 3.5,
                  tx: 0, ty: 0, tz: 0, qx: 0, qy: 0, qz: 0, qw: 1,
                  confidence: nil, colourAt: { _, _, _ in (0, 0, 0) })
  let c5 = fuser5.finish()
  guard c5.pointCount == 0, fuser5.stats.samples == 0, fuser5.stats.framesFused == 1 else {
    harnessFail("fusion 5: out-of-window samples leaked (\(fuser5.stats), \(c5.pointCount) points)")
  }

  // 6) The cap refuses NEW voxels: cap 2 — frame A fills voxel 1, frame B
  //    (camera moved +0.5 m in z, so all samples land in a new voxel) fills
  //    voxel 2, frame C's 16 samples all try new voxels and are refused.
  let fuser6 = VoxelFuser(config: VoxelFuser.Config(
    voxelSize: 0.1, voxelCap: 2, minDepth: 0.2, maxDepth: 8.0))
  fuser6.addFrame(depth: flatDepth, width: w4, height: h4,
                  fx: 100, fy: 100, cx: -0.5, cy: 3.5,
                  tx: 0, ty: 0, tz: 0, qx: 0, qy: 0, qz: 0, qw: 1,
                  confidence: nil, colourAt: { _, _, _ in (0, 0, 0) })
  fuser6.addFrame(depth: flatDepth, width: w4, height: h4,
                  fx: 100, fy: 100, cx: -0.5, cy: 3.5,
                  tx: 0, ty: 0, tz: 0.5, qx: 0, qy: 0, qz: 0, qw: 1,
                  confidence: nil, colourAt: { _, _, _ in (0, 0, 0) })
  fuser6.addFrame(depth: flatDepth, width: w4, height: h4,
                  fx: 100, fy: 100, cx: -0.5, cy: 3.5,
                  tx: 0, ty: 0, tz: 1.0, qx: 0, qy: 0, qz: 0, qw: 1,
                  confidence: nil, colourAt: { _, _, _ in (0, 0, 0) })
  guard fuser6.stats.voxels == 2, fuser6.stats.refusedVoxels == 16 else {
    harnessFail("fusion 6: voxels \(fuser6.stats.voxels), refused \(fuser6.stats.refusedVoxels), want 2/16")
  }

  // 7) The fused STC1 bytes: magic, count, flags 0x1|0x2|0x4|0x8, then
  //    positions, RGBA (alpha 255), confidence, counts, classification.
  let cloud = VoxelFuser.FusedCloud(
    positions: [1.5, -2.25, 3.0], colors: [200, 100, 50],
    confidence: [0.75], counts: [7], classification: [0], pointCount: 1)
  let stc = encodeFusedStc1(cloud)
  func u32le(_ b: [UInt8], _ o: Int) -> UInt32 {
    UInt32(b[o]) | (UInt32(b[o + 1]) << 8) | (UInt32(b[o + 2]) << 16) | (UInt32(b[o + 3]) << 24)
  }
  guard stc.count == 12 + 1 * (12 + 4 + 4 + 4 + 1) else {
    harnessFail("fusion 7: STC1 is \(stc.count) bytes, want \(12 + 25)")
  }
  guard u32le(stc, 0) == 0x5354_4331, u32le(stc, 4) == 1,
        u32le(stc, 8) == 0x1 | 0x2 | 0x4 | 0x8 else {
    harnessFail("fusion 7: STC1 header wrong (magic/count/flags)")
  }
  guard stc[12 + 12 + 3] == 255 else {
    harnessFail("fusion 7: STC1 alpha byte is \(stc[12 + 12 + 3]), want 255")
  }
  guard u32le(stc, 12 + 16) == 0x3F40_0000 else { // 0.75f
    harnessFail("fusion 7: STC1 confidence bytes wrong")
  }
  guard u32le(stc, 12 + 20) == 7, stc[12 + 24] == 0 else {
    harnessFail("fusion 7: STC1 count/classification bytes wrong")
  }

  // 8) THE BRIEF'S HAND-COMPUTED CASE: three samples in two frames, of which
  //    two fall into ONE voxel. Frame A: width 2 × height 1, depth [1, 1],
  //    fx = fy = 100, cx = cy = −0.5, identity pose. px = (u + 0.5)/100 ∈
  //    {0.005, 0.015} → ix = floor(px/0.1) = 0 for both; py = −0.005 →
  //    iy = floor(−0.05) = −1; z = 1 → iz = floor(−1/0.1) = −10 (0.1 is not
  //    exactly representable, −1/0.1 ≈ −9.999…, floor −10). ONE voxel.
  //    Confidence [2, 0] → sample confidences 1.0 and 0.0 — the confidence-0
  //    sample is STILL a sample (no filter), so the count must be 2 and the
  //    mean confidence 0.5. Mean position ((0.005 + 0.015)/2, −0.005, −1) =
  //    (0.01, −0.005, −1). Frame B: the same camera translated tz = +0.5, so
  //    z → −0.5 and iz = −5: a SECOND voxel; its depth [0.05, 1] has only
  //    u = 1 inside the window (0.05 < minDepth 0.2 drops u = 0) → ONE
  //    sample, count 1, mean (0.015, −0.005, −0.5), confidence 1/2 = 0.5.
  let w2 = 2, h2 = 1
  let fuser8 = VoxelFuser(config: VoxelFuser.Config(
    voxelSize: 0.1, voxelCap: 1000, minDepth: 0.2, maxDepth: 8.0))
  fuser8.addFrame(depth: [1.0, 1.0], width: w2, height: h2,
                  fx: 100, fy: 100, cx: -0.5, cy: -0.5,
                  tx: 0, ty: 0, tz: 0, qx: 0, qy: 0, qz: 0, qw: 1,
                  confidence: [2, 0], colourAt: { _, _, _ in (10, 20, 30) })
  fuser8.addFrame(depth: [0.05, 1.0], width: w2, height: h2,
                  fx: 100, fy: 100, cx: -0.5, cy: -0.5,
                  tx: 0, ty: 0, tz: 0.5, qx: 0, qy: 0, qz: 0, qw: 1,
                  confidence: [2, 1], colourAt: { _, _, _ in (200, 100, 50) })
  let c8 = fuser8.finish()
  guard c8.pointCount == 2, fuser8.stats.framesFused == 2,
        fuser8.stats.samples == 3, fuser8.stats.voxels == 2 else {
    harnessFail("fusion 8: \(c8.pointCount) points, stats \(fuser8.stats), want 2 points / 2 frames / 3 samples / 2 voxels")
  }
  // Slot order is table order, not insertion order: find each point BY its
  // count (2 and 1), then check that point's hand-computed mean.
  guard let i2 = c8.counts.firstIndex(of: 2), let i1 = c8.counts.firstIndex(of: 1) else {
    harnessFail("fusion 8: counts \(c8.counts), want exactly one 2 and one 1")
  }
  guard approx(c8.positions[i2 * 3], 0.01), approx(c8.positions[i2 * 3 + 1], -0.005),
        approx(c8.positions[i2 * 3 + 2], -1), approx(c8.confidence[i2], 0.5),
        c8.colors[i2 * 3] == 10, c8.colors[i2 * 3 + 1] == 20,
        c8.colors[i2 * 3 + 2] == 30, c8.classification[i2] == 0 else {
    harnessFail("fusion 8: two-sample voxel is (\(c8.positions[i2 * 3]), \(c8.positions[i2 * 3 + 1]), \(c8.positions[i2 * 3 + 2])) conf \(c8.confidence[i2]), want (0.01, −0.005, −1) conf 0.5")
  }
  guard approx(c8.positions[i1 * 3], 0.015), approx(c8.positions[i1 * 3 + 1], -0.005),
        approx(c8.positions[i1 * 3 + 2], -0.5), approx(c8.confidence[i1], 0.5),
        c8.colors[i1 * 3] == 200, c8.colors[i1 * 3 + 1] == 100,
        c8.colors[i1 * 3 + 2] == 50 else {
    harnessFail("fusion 8: one-sample voxel is (\(c8.positions[i1 * 3]), \(c8.positions[i1 * 3 + 1]), \(c8.positions[i1 * 3 + 2])) conf \(c8.confidence[i1]), want (0.015, −0.005, −0.5) conf 0.5")
  }

  // 9) A CAP OF 1: one voxel, one refusal — and the surviving voxel keeps
  //    accumulating: frame A once more → count 2 + 2 = 4, voxels still 1,
  //    refusedVoxels still 1, mean confidence (1 + 0 + 1 + 0)/4 = 0.5.
  let fuser9 = VoxelFuser(config: VoxelFuser.Config(
    voxelSize: 0.1, voxelCap: 1, minDepth: 0.2, maxDepth: 8.0))
  fuser9.addFrame(depth: [1.0, 1.0], width: w2, height: h2,
                  fx: 100, fy: 100, cx: -0.5, cy: -0.5,
                  tx: 0, ty: 0, tz: 0, qx: 0, qy: 0, qz: 0, qw: 1,
                  confidence: [2, 0], colourAt: { _, _, _ in (0, 0, 0) })
  fuser9.addFrame(depth: [0.05, 1.0], width: w2, height: h2,
                  fx: 100, fy: 100, cx: -0.5, cy: -0.5,
                  tx: 0, ty: 0, tz: 0.5, qx: 0, qy: 0, qz: 0, qw: 1,
                  confidence: [2, 1], colourAt: { _, _, _ in (0, 0, 0) })
  fuser9.addFrame(depth: [1.0, 1.0], width: w2, height: h2,
                  fx: 100, fy: 100, cx: -0.5, cy: -0.5,
                  tx: 0, ty: 0, tz: 0, qx: 0, qy: 0, qz: 0, qw: 1,
                  confidence: [2, 0], colourAt: { _, _, _ in (0, 0, 0) })
  let c9 = fuser9.finish()
  guard fuser9.stats.voxels == 1, fuser9.stats.refusedVoxels == 1,
        c9.pointCount == 1, c9.counts == [4], approx(c9.confidence[0], 0.5) else {
    harnessFail("fusion 9: cap 1 gives stats \(fuser9.stats), counts \(c9.counts), conf \(c9.confidence), want 1 voxel / 1 refusal / [4] / 0.5")
  }
  print("harness fusion assertions: OK (9 groups)")
}
