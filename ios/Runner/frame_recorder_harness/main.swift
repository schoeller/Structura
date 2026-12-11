import Foundation

// CI HARNESS for the iPhone STR1 frame recorder (macOS command-line program).
//
// Compiled WITHOUT Xcode by the CI step:
//   swiftc -O FrameRecorder.swift frame_recorder_harness/main.swift -o harness
//   ./harness out/rec.str1
//
// It drives ONLY the pure encoder in FrameRecorder.swift (no ARKit/UIKit —
// that extraction lives in the plugin) and writes a tiny recording with 3
// synthetic frames: depth 64×48, camera Y 96×54 / chroma 48×27, known byte
// patterns. The produced file is then read by the Android Kotlin
// `RecordingReader` in a JVM test — byte-exact format verification.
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
  confidenceSoftExponent: 1.0, confidenceSoftFloor: 0.05)

guard let recorder = FrameRecorder(directory: recordDir, settings: settings) else {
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
    depthToCameraPixels: uvGrid)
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

// Frame 1: every optional section present (confidence exercises the branch
// Android's LiDAR path uses; iOS itself always omits it).
// Frame 2: no confidence (the ALWAYS-iOS shape).
// Frame 3: no cpuIntrinsics, no uv grid, trackingState = 1 (PAUSED) —
// exercises the absent branches and a non-zero tracking field.
let frames = [
  syntheticFrame(id: 1, tracking: 0, confidence: makeConfidence(),
                 cpuIntrinsics: IntrinsicsRecord(fx: 60, fy: 60, cx: 48, cy: 27,
                                                 width: Int32(yW), height: Int32(yH)),
                 uvGrid: makeUvGrid()),
  syntheticFrame(id: 2, tracking: 0, confidence: nil,
                 cpuIntrinsics: IntrinsicsRecord(fx: 60, fy: 60, cx: 48, cy: 27,
                                                 width: Int32(yW), height: Int32(yH)),
                 uvGrid: makeUvGrid()),
  syntheticFrame(id: 3, tracking: 1, confidence: nil,
                 cpuIntrinsics: nil, uvGrid: nil),
]

for frame in frames {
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

print("framesWritten=\(recorder.stats.framesWritten)")
print("bytesWritten=\(recorder.stats.bytesWritten)")
print("complete=\(recorder.stats.complete)")
print("path=\(finalPath)")
