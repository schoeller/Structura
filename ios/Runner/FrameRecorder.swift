import Foundation

// MARK: - STR1 recording format (iPhone frame recorder)
//
// A byte-exact Swift mirror of the Android STR1 recording writer —
// android/app/src/main/kotlin/com/sinhaankur/structura/Recording.kt,
// format VERSION 6 (`Recording`, `RecordingWriter`; version 4 plus the
// version 5 distance-weight settings, the contract 4b header JSON and the
// contract 4a trailing sections). An iPhone recording
// (`frames.str1` + `frames.str1.meta.json`) must be readable by the Kotlin
// `RecordingReader`, so every field below cites the Kotlin line it mirrors.
//
// This file is deliberately FREE of ARKit/UIKit/Flutter imports: only
// Foundation, so the encoder compiles unchanged on macOS for the CI harness
// (`ios/Runner/frame_recorder_harness/main.swift`), where the produced file
// is decoded by the Android JVM reader. The ARKit-side extraction that feeds
// `FramePacketRecord` lives in StructuraCapturePlugin.swift.
//
// Threading: NOT thread-safe. On iOS every call lands on the main thread
// (ARSession delegate queue + Flutter method channel).

// MARK: Format constants (mirror `object Recording`)

enum Str1Format {
  /// `Recording.MAGIC` = 0x53545231 ('STR1' as an Int32).
  static let magic: UInt32 = 0x5354_5231
  /// `Recording.FOOTER` = MAGIC xor 0x45 — the clean-final trailer word.
  static let footer: UInt32 = magic ^ 0x45
  /// `Recording.VERSION` — the layout THIS file writes. Version 6 = version 5
  /// (the four distance-weight settings appended to the binary settings block)
  /// plus, after that block, a JSON settings object (contract 4b) and, per
  /// frame block, three trailing sections behind their own flag bytes
  /// (contract 4a): light, pose correction, second depth map. The Android
  /// reader of this contract (version branches of `RecordingReader`) walks
  /// all three sections; older readers ignore what they do not know.
  static let version: UInt32 = 6
  /// `RECORDING_BUFFER_BYTES` — frames buffer in memory; at most this many
  /// bytes sit unflushed before a write to the FileHandle.
  static let bufferBytes = 1 << 20
  /// `Recording.recordingSyncIntervalMs` — minimum interval (ms) between
  /// durable-media syncs while the recording is OPEN (always again at close,
  /// before the rename). Crash-safety contract mirrors Android: up to the
  /// last interval of frames may be lost if the process is killed.
  static let syncIntervalMs: Double = 5000
  /// `Recording.FILE_EXTENSION` — the final file name inside the record dir.
  static let fileName = "frames.str1"
  /// `Recording.PARTIAL_EXTENSION`.
  static let partialSuffix = ".partial"
}

// MARK: CRC (mirror `crc32`/`CRC32_TABLE` in Recording.kt)

enum Str1CRC32 {
  /// The reader's EXACT CRC-32: polynomial 0xEDB88320 (reflected), init 0,
  /// NO pre/post conditioning (Kotlin: `crc32Byte(crc, byte) =
  /// (crc ushr 8) xor CRC32_TABLE[(crc xor byte) and 0xFF]`, crc starts 0).
  /// This is deliberately NOT zlib's standard CRC-32 (which pre/post-XORs
  /// with 0xFFFFFFFF) — the values differ.
  static let table: [UInt32] = {
    var t = [UInt32](repeating: 0, count: 256)
    for n in 0..<256 {
      var c: UInt32 = UInt32(n)
      for _ in 0..<8 {
        c = (c & 1) != 0 ? (0xEDB8_8320 ^ (c >> 1)) : (c >> 1)
      }
      t[n] = c
    }
    return t
  }()

  /// CRC over a whole byte array (Kotlin `crc32(bytes)`).
  static func checksum(_ bytes: [UInt8]) -> UInt32 {
    var crc: UInt32 = 0
    for b in bytes {
      crc = (crc >> 8) ^ table[Int((crc ^ UInt32(b)) & 0xFF)]
    }
    return crc
  }
}

// MARK: Little-endian byte sink

/// Sequential little-endian byte builder — the wire byte order of the whole
/// format (Java `ByteBuffer.order(LITTLE_ENDIAN)`), host-endian independent
/// (same style as `putLe32` in StructuraCapturePlugin.swift).
struct Str1ByteSink {
  private(set) var bytes: [UInt8] = []

  mutating func u8(_ v: UInt8) { bytes.append(v) }

  mutating func u32(_ v: UInt32) {
    bytes.append(UInt8(truncatingIfNeeded: v))
    bytes.append(UInt8(truncatingIfNeeded: v >> 8))
    bytes.append(UInt8(truncatingIfNeeded: v >> 16))
    bytes.append(UInt8(truncatingIfNeeded: v >> 24))
  }

  mutating func i32(_ v: Int32) { u32(UInt32(bitPattern: v)) }

  mutating func i64(_ v: Int64) {
    let w = UInt64(bitPattern: v)
    u32(UInt32(truncatingIfNeeded: w))
    u32(UInt32(truncatingIfNeeded: w >> 32))
  }

  /// IEEE-754 binary32, little-endian (Kotlin `putFloat`).
  mutating func f32(_ v: Float) { u32(v.bitPattern) }

  mutating func raw(_ src: [UInt8]) { bytes.append(contentsOf: src) }
}

// MARK: Packet data types (`RawFramePacket` mirrors)

/// `FramePose` mirror: translation in metres + unit quaternion (x,y,z,w),
/// the ARCore camera convention (right-handed, +Y up, −Z forward), as a
/// WORLD-FROM-CAMERA transform. ARKit's camera space uses the same axes
/// (+X right, +Y up, +Z toward the viewer ⇒ forward −Z) and ARKit's world is
/// right-handed gravity-aligned +Y up like ARCore's, so ARKit values are
/// written through unchanged (assumption stated in the plugin).
struct FramePoseRecord {
  var tx: Float
  var ty: Float
  var tz: Float
  var qx: Float
  var qy: Float
  var qz: Float
  var qw: Float

  /// Build from a world-from-camera rigid transform given as translation and
  /// ROW-MAJOR rotation entries r[row][col] (simd columns.0 = (m00,m10,m20),
  /// so the plugin passes r00 = t.columns.0.x, r01 = t.columns.1.x, …).
  /// Standard Shepperd extraction of q = (x,y,z,w).
  static func make(translation: (Float, Float, Float),
                   r00: Float, r01: Float, r02: Float,
                   r10: Float, r11: Float, r12: Float,
                   r20: Float, r21: Float, r22: Float) -> FramePoseRecord {
    let tr = r00 + r11 + r22
    var qx: Float = 0, qy: Float = 0, qz: Float = 0, qw: Float = 1
    if tr > 0 {
      let s = (tr + 1.0).squareRoot() * 2
      qw = 0.25 * s
      qx = (r21 - r12) / s
      qy = (r02 - r20) / s
      qz = (r10 - r01) / s
    } else if r00 > r11 && r00 > r22 {
      let s = (1.0 + r00 - r11 - r22).squareRoot() * 2
      qw = (r21 - r12) / s
      qx = 0.25 * s
      qy = (r01 + r10) / s
      qz = (r02 + r20) / s
    } else if r11 > r22 {
      let s = (1.0 + r11 - r00 - r22).squareRoot() * 2
      qw = (r02 - r20) / s
      qx = (r01 + r10) / s
      qy = 0.25 * s
      qz = (r12 + r21) / s
    } else {
      let s = (1.0 + r22 - r00 - r11).squareRoot() * 2
      qw = (r10 - r01) / s
      qx = (r02 + r20) / s
      qy = (r12 + r21) / s
      qz = 0.25 * s
    }
    return FramePoseRecord(tx: translation.0, ty: translation.1, tz: translation.2,
                           qx: qx, qy: qy, qz: qz, qw: qw)
  }
}

/// `Intrinsics` mirror: pinhole intrinsics in the pixel space of the image
/// they belong to (fx, fy, cx, cy + image dimensions).
struct IntrinsicsRecord {
  var fx: Float
  var fy: Float
  var cx: Float
  var cy: Float
  var width: Int32
  var height: Int32
}

/// `CameraYuvPlanes` mirror: three owned byte planes of the stored (already
/// subsampled) camera image. The plugin writes TIGHT rows with pixelStride 1
/// and separate U/V planes (de-interleaved from ARKit's CbCr).
struct FrameYuvRecord {
  var y: [UInt8]
  var u: [UInt8]
  var v: [UInt8]
  /// LUMA plane dimensions (chroma is exactly half — the reader indexes
  /// chroma at (x/2, y/2) against these).
  var width: Int32
  var height: Int32
  var yRowStride: Int32
  var uRowStride: Int32
  var vRowStride: Int32
  var yPixelStride: Int32
  var uPixelStride: Int32
  var vPixelStride: Int32

  /// Accessible bytes through the last sample (CameraYuvPlanes.usedBytes).
  var yUsedBytes: Int32 { yRowStride * (height - 1) + yPixelStride * (width - 1) + 1 }
  var uUsedBytes: Int32 { uRowStride * (height / 2 - 1) + uPixelStride * (width / 2 - 1) + 1 }
  var vUsedBytes: Int32 { vRowStride * (height / 2 - 1) + vPixelStride * (width / 2 - 1) + 1 }

  /// Tight, one byte per sample: rowStride == width, pixelStride == 1.
  static func tight(y: [UInt8], u: [UInt8], v: [UInt8],
                    width: Int32, height: Int32) -> FrameYuvRecord {
    FrameYuvRecord(y: y, u: u, v: v, width: width, height: height,
                   yRowStride: width, uRowStride: width / 2, vRowStride: width / 2,
                   yPixelStride: 1, uPixelStride: 1, vPixelStride: 1)
  }
}

/// The plain-data frame packet the recorder serialises (`RawFramePacket`
/// mirror — no CV buffers, so the encoder is testable off-device).
struct FramePacketRecord {
  /// Session-unique id; 0 means "absent" to the Android reader, which then
  /// substitutes the 1-based frame position — the plugin always sends ≥ 1.
  var packetId: Int64
  var frameTimestampNanos: Int64
  var depthTimestampNanos: Int64
  var cameraTimestampNanos: Int64
  /// Android `TrackingStates` mirror: 0 TRACKING, 1 PAUSED, 2 STOPPED.
  /// The iOS extractor only records while ARKit tracking is `.normal`,
  /// so it always writes 0 (non-normal frames are SKIPPED, by design).
  var trackingState: Int32
  var pose: FramePoseRecord
  /// Intrinsics matching the DEPTH image's field of view.
  var depthIntrinsics: IntrinsicsRecord
  /// Intrinsics of the STORED (subsampled) camera image; nil omits the block.
  var cpuIntrinsics: IntrinsicsRecord?
  /// DEPTH16: 16-bit LITTLE-ENDIAN millimetres, 0 = invalid, clamped 65535.
  /// Tight rows: `depthRowStride == depthWidth * 2`.
  var depth16: [UInt8]
  var depthWidth: Int32
  var depthHeight: Int32
  var depthRowStride: Int32
  /// One confidence byte per depth pixel. Apple provides no confidence
  /// image — iOS always writes nil, the same "hasConfidence = false"
  /// representation Android uses when its confidence image is missing.
  var confidence: [UInt8]?
  var confidenceRowStride: Int32
  var cameraYuv: FrameYuvRecord?
  /// Per-depth-pixel colour lookup: for depth pixel (u,v), the STORED camera
  /// image pixel at [2·(v·w+u)], [2·(v·w+u)+1] (Android semantic). Nil omits.
  var depthToCameraPixels: [Float]?
  // ── VERSION 6 trailing sections (contract 4a; each nil → flag byte 0) ──
  /// Light estimate of the frame (contract 4a light section). The ARKit
  /// extraction stays in the plugin; this carries plain values only.
  var light: Str1LightRecord?
  /// The pose correction the fusion used (contract 4a pose-correction
  /// section). The block's own `pose` above stays the pose ARKit gave.
  /// nil (flag 0) until the floor estimator produces a fit.
  var poseCorrection: Str1PoseCorrectionRecord?
  /// A second depth map (contract 4a second-depth section) — on iOS the
  /// `smoothedSceneDepth` map, when the start argument `recordSmoothedDepth`
  /// was true. nil omits the section (flag 0).
  var depth2: Str1Depth2Record?
}

// MARK: Version 6 section records (contract 4a — plain values, no ARKit)

/// The light section (exactly 52 bytes on the wire): lightMode i32,
/// ambientIntensity f32, colorTemperature f32, rgbCorrection f32×3,
/// exposureNanos i64, exposureOffset f32, sensitivityIso i32, awbMode i32,
/// neutralColorPoint f32×2. `Str1LightRecord` carries the values iOS varies;
/// the encoder writes the iOS-constant fields (rgbCorrection 1,1,1;
/// sensitivityIso 0; awbMode −1; neutralColorPoint 0,0 — no ARCore
/// equivalents exist on iOS) and lightMode 1.
struct Str1LightRecord {
  /// `ARLightEstimate.ambientIntensity`, lumen/m²; 0 when absent.
  var ambientIntensity: Float
  /// `ARLightEstimate.ambientColorTemperature`, kelvin; 0 when absent.
  var colorTemperature: Float
  /// `ARCamera.exposureDuration` in nanoseconds; 0 when absent.
  var exposureNanos: Int64
  /// `ARCamera.exposureOffset`; 0 when absent.
  var exposureOffset: Float
}

/// The pose-correction section (exactly 52 bytes on the wire): correctedPose
/// f32×7 (tx,ty,tz,qx,qy,qz,qw — the pose the FUSION used), floorNormal
/// f32×3 (unit normal, world frame), floorOffset f32 (signed distance of the
/// plane from the world origin along the normal, metres), source i32, inliers
/// i32.
struct Str1PoseCorrectionRecord {
  var tx: Float
  var ty: Float
  var tz: Float
  var qx: Float
  var qy: Float
  var qz: Float
  var qw: Float
  var nx: Float
  var ny: Float
  var nz: Float
  var floorOffset: Float
  /// 1 the frame's own depth; 2 the platform's horizontal plane; 0 carried
  /// over from the last accepted fit.
  var source: Int32
  var inliers: Int32
}

/// The second-depth section: width, height, rowStride, usedBytes i32×4,
/// intrinsics f32×4 (fx, fy, cx, cy of THIS map), then `usedBytes` data bytes
/// of u16 little-endian millimetres, 0 = invalid — the same encoding as the
/// first depth map.
struct Str1Depth2Record {
  var width: Int32
  var height: Int32
  var rowStride: Int32
  /// fx, fy, cx, cy in the pixel space of THIS map.
  var fx: Float
  var fy: Float
  var cx: Float
  var cy: Float
  /// u16 LE millimetres, tight or strided per `rowStride`, 0 = invalid.
  var data: [UInt8]
}

// MARK: Settings block (`writeSettings` mirror)

/// The v4 settings block fields (`CaptureSettings`), encoded exactly like
/// `RecordingWriter.writeSettings`: an Int32 length word followed by the
/// fields below in order. NOTE: the block is BINARY, not JSON — a JSON string
/// would not be readable by the Kotlin reader.
struct Str1Settings {
  var modeLabel: String
  var voxelSizeMeters: Float
  var minDepthMeters: Float
  var maxDepthMeters: Float
  var maxWeight: Float
  var hardVoxelCap: Int32
  var depthStepPixels: Int32
  var minConfidence: Int32
  var incidenceEnabled: Bool
  var minIncidenceCos: Float
  /// DepthEdgePolicy.DROP → true.
  var edgeDrop: Bool
  var edgeWeight: Float
  /// IntegrationMode.VOXEL_CENTER → true.
  var voxelCenter: Bool
  /// v3: live-snapshot cadence.
  var liveSnapshotFrames: Int32
  /// v4 fusion gates:
  var edgeThresholdRelative: Float
  var edgeThresholdMinMeters: Float
  var missingConfidenceWeight: Float
  var rejectStalePoseDepthPairs: Bool
  /// ConfidenceMode.SOFT → true.
  var confidenceSoft: Bool
  var confidenceSoftExponent: Float
  var confidenceSoftFloor: Float
  /// VERSION 5: the four distance-weight settings Android appends
  /// (`RecordingWriter.writeSettings`, Recording.kt:279–282). iOS does NOT use
  /// a distance weight — the switch is off. The BAND is written as Android's
  /// own default 4 / 6 / 0.25, NOT as zeros: the reader builds CaptureSettings
  /// from these fields and its constructor demands start > 0, end ≥ start and
  /// floor in 0..1 (FusionCore.kt:402–408) — a 0/0/0 band makes it refuse the
  /// WHOLE recording at its header (MEASURED, IosRecordingInteropTest). With
  /// the switch off the band weights nothing: `distanceWeightEnabled=false`
  /// restores full weight for every sample (FusionCore.kt:359, :425), and
  /// 4 / 6 / 0.25 is the band Android itself reads as its default
  /// (FusionCore.kt:363–365).
  var distanceWeightEnabled: Bool
  var distanceWeightStartMeters: Float
  var distanceWeightEndMeters: Float
  var distanceWeightFloor: Float

  func encode() -> [UInt8] {
    var body = Str1ByteSink()
    let modeUtf8 = Array(modeLabel.utf8)
    body.i32(Int32(modeUtf8.count))
    body.raw(modeUtf8)
    body.f32(voxelSizeMeters)
    body.f32(minDepthMeters)
    body.f32(maxDepthMeters)
    body.f32(maxWeight)
    body.i32(hardVoxelCap)
    body.i32(depthStepPixels)
    body.i32(minConfidence)
    body.u8(incidenceEnabled ? 1 : 0)
    body.f32(minIncidenceCos)
    body.u8(edgeDrop ? 1 : 0)
    body.f32(edgeWeight)
    body.u8(voxelCenter ? 1 : 0)
    body.i32(liveSnapshotFrames) // VERSION 3
    body.f32(edgeThresholdRelative) // VERSION 4
    body.f32(edgeThresholdMinMeters)
    body.f32(missingConfidenceWeight)
    body.u8(rejectStalePoseDepthPairs ? 1 : 0)
    body.u8(confidenceSoft ? 1 : 0)
    body.f32(confidenceSoftExponent)
    body.f32(confidenceSoftFloor)
    body.u8(distanceWeightEnabled ? 1 : 0) // VERSION 5 (always 0 from iOS)
    body.f32(distanceWeightStartMeters)
    body.f32(distanceWeightEndMeters)
    body.f32(distanceWeightFloor)
    // Settings have only a length word; unlike frame blocks, no reserved word.
    var out = Str1ByteSink()
    out.i32(Int32(body.bytes.count))
    out.raw(body.bytes)
    return out.bytes
  }
}

// MARK: Frame block encoder (byte-exact `RecordingWriter.serialize` mirror)

enum FrameBlockEncoder {
  enum EncodeError: Error, CustomStringConvertible {
    case planeTooShort(String)

    var description: String {
      switch self {
      case .planeTooShort(let what): return "plane too short: \(what)"
      }
    }
  }

  /// One CRC'd frame-block payload. Field order and widths are byte-exact
  /// with `RecordingWriter.serialize` (v4), then the VERSION 6 trailing
  /// sections (contract 4a — written only by this v6 layout, after the last
  /// existing section, the depth-to-camera table):
  ///   i64 packetId, i64 frameTs, i64 depthTs, i64 cameraTs,
  ///   i32 trackingState,
  ///   7×f32 pose (tx,ty,tz,qx,qy,qz,qw),
  ///   4×f32 depthIntrinsics (fx,fy,cx,cy), i32 w, i32 h,
  ///   u8 hasCpuIntrinsics [1: 4×f32 + i32 w + i32 h],
  ///   i32 depthWidth, i32 depthHeight, i32 depthRowStride, i32 depthUsedBytes,
  ///   depth bytes,
  ///   u8 hasConfidence [1: i32 rowStride, i32 usedBytes, bytes],
  ///   u8 hasYuv [1: 11×i32 (w,h,yRow,uRow,vRow,yPix,uPix,vPix,yBytes,uBytes,vBytes),
  ///              Y bytes, U bytes, V bytes],
  ///   u8 hasUvGrid [1: i32 floatCount, floatCount×f32],
  ///   u8 hasLight [1: the 52-byte light section],
  ///   u8 hasPoseFix [1: the 52-byte pose-correction section],
  ///   u8 hasDepth2 [1: i32 w, i32 h, i32 rowStride, i32 usedBytes,
  ///                 4×f32 intrinsics, data bytes].
  static func encode(_ p: FramePacketRecord) throws -> [UInt8] {
    var o = Str1ByteSink()
    o.i64(p.packetId)
    o.i64(p.frameTimestampNanos)
    o.i64(p.depthTimestampNanos)
    o.i64(p.cameraTimestampNanos)
    o.i32(p.trackingState)
    o.f32(p.pose.tx)
    o.f32(p.pose.ty)
    o.f32(p.pose.tz)
    o.f32(p.pose.qx)
    o.f32(p.pose.qy)
    o.f32(p.pose.qz)
    o.f32(p.pose.qw)
    o.f32(p.depthIntrinsics.fx)
    o.f32(p.depthIntrinsics.fy)
    o.f32(p.depthIntrinsics.cx)
    o.f32(p.depthIntrinsics.cy)
    o.i32(p.depthIntrinsics.width)
    o.i32(p.depthIntrinsics.height)
    if let cpu = p.cpuIntrinsics {
      o.u8(1)
      o.f32(cpu.fx)
      o.f32(cpu.fy)
      o.f32(cpu.cx)
      o.f32(cpu.cy)
      o.i32(cpu.width)
      o.i32(cpu.height)
    } else {
      o.u8(0)
    }
    // ── depth ──
    let depthUsed = Int(p.depthRowStride) * (Int(p.depthHeight) - 1) + 2 * Int(p.depthWidth)
    guard depthUsed >= 0 && depthUsed <= p.depth16.count else {
      throw EncodeError.planeTooShort("depth: need \(depthUsed), have \(p.depth16.count)")
    }
    o.i32(p.depthWidth)
    o.i32(p.depthHeight)
    o.i32(p.depthRowStride)
    o.i32(Int32(depthUsed))
    o.raw(Array(p.depth16[0..<depthUsed]))
    // ── confidence (absent on iOS) ──
    if let conf = p.confidence {
      let used = Int(p.confidenceRowStride) * (Int(p.depthHeight) - 1) + Int(p.depthWidth)
      guard used >= 0 && used <= conf.count else {
        throw EncodeError.planeTooShort("confidence: need \(used), have \(conf.count)")
      }
      o.u8(1)
      o.i32(p.confidenceRowStride)
      o.i32(Int32(used))
      o.raw(Array(conf[0..<used]))
    } else {
      o.u8(0)
    }
    // ── camera YUV ──
    if let yuv = p.cameraYuv {
      let yUsed = Int(yuv.yUsedBytes)
      let uUsed = Int(yuv.uUsedBytes)
      let vUsed = Int(yuv.vUsedBytes)
      guard yUsed >= 0 && yUsed <= yuv.y.count,
            uUsed >= 0 && uUsed <= yuv.u.count,
            vUsed >= 0 && vUsed <= yuv.v.count else {
        throw EncodeError.planeTooShort("yuv")
      }
      o.u8(1)
      o.i32(yuv.width)
      o.i32(yuv.height)
      o.i32(yuv.yRowStride)
      o.i32(yuv.uRowStride)
      o.i32(yuv.vRowStride)
      o.i32(yuv.yPixelStride)
      o.i32(yuv.uPixelStride)
      o.i32(yuv.vPixelStride)
      o.i32(Int32(yUsed))
      o.i32(Int32(uUsed))
      o.i32(Int32(vUsed))
      o.raw(Array(yuv.y[0..<yUsed]))
      o.raw(Array(yuv.u[0..<uUsed]))
      o.raw(Array(yuv.v[0..<vUsed]))
    } else {
      o.u8(0)
    }
    // ── depth → camera grid ──
    if let uv = p.depthToCameraPixels {
      o.u8(1)
      o.i32(Int32(uv.count)) // FLOAT count, like Android (uv.size)
      for f in uv { o.f32(f) }
    } else {
      o.u8(0)
    }
    // ── VERSION 6: the three trailing sections (contract 4a) ──
    // Light: lightMode 1 (ambient intensity + colour temperature, the iOS
    // case). The four ARCore-only fields carry iOS's neutral constants: the
    // platform gives no colour correction (1,1,1), no sensor sensitivity (0),
    // no auto-white-balance mode (−1 = "absent") and no neutral colour point
    // (0,0) — the values the contract fixes for "absent".
    if let light = p.light {
      o.u8(1)
      o.i32(1) // lightMode: ambient intensity + colour temperature
      o.f32(light.ambientIntensity)
      o.f32(light.colorTemperature)
      o.f32(1); o.f32(1); o.f32(1) // rgbCorrection: absent on iOS
      o.i64(light.exposureNanos)
      o.f32(light.exposureOffset)
      o.i32(0) // sensitivityIso: absent on iOS
      o.i32(-1) // awbMode: absent on iOS
      o.f32(0); o.f32(0) // neutralColorPoint: absent on iOS
    } else {
      o.u8(0)
    }
    // Pose correction: the pose the fusion USED (correctedPose), plus the
    // floor estimate that produced it. The block's own pose above stays the
    // pose the platform gave (contract 4a).
    if let fix = p.poseCorrection {
      o.u8(1)
      o.f32(fix.tx); o.f32(fix.ty); o.f32(fix.tz)
      o.f32(fix.qx); o.f32(fix.qy); o.f32(fix.qz); o.f32(fix.qw)
      o.f32(fix.nx); o.f32(fix.ny); o.f32(fix.nz)
      o.f32(fix.floorOffset)
      o.i32(fix.source)
      o.i32(fix.inliers)
    } else {
      o.u8(0)
    }
    // Second depth map: u16 millimetres like the first map, with ITS OWN
    // intrinsics in the section header.
    if let d2 = p.depth2 {
      let used = Int(d2.rowStride) * (Int(d2.height) - 1) + 2 * Int(d2.width)
      guard used >= 0 && used <= d2.data.count else {
        throw EncodeError.planeTooShort("depth2: need \(used), have \(d2.data.count)")
      }
      o.u8(1)
      o.i32(d2.width)
      o.i32(d2.height)
      o.i32(d2.rowStride)
      o.i32(Int32(used))
      o.f32(d2.fx); o.f32(d2.fy); o.f32(d2.cx); o.f32(d2.cy)
      o.raw(Array(d2.data[0..<used]))
    } else {
      o.u8(0)
    }
    return o.bytes
  }
}

// MARK: The recorder (`RecordingWriter` mirror)

/// Stats mirror (`RecordingStats`) — the diagnostics `recording` object and
/// the meta json counters. Main-thread only.
struct FrameRecorderStats {
  var framesWritten: Int64 = 0
  var bytesWritten: Int64 = 8 // header counts from open, like Android
  var appendFailures: Int64 = 0
  var closeFailures: Int64 = 0

  var complete: Bool { appendFailures == 0 && closeFailures == 0 }

  /// Byte-exact `RecordingStats.toJson()`.
  func toJson() -> String {
    return "{\"framesWritten\":\(framesWritten),\"bytesWritten\":\(bytesWritten)," +
        "\"appendFailures\":\(appendFailures),\"closeFailures\":\(closeFailures)," +
        "\"complete\":\(complete ? "true" : "false")}"
  }
}

enum FrameRecorderError: Error, CustomStringConvertible {
  case alreadyClosed
  case failedEarlier(frames: Int)
  case settingsNotWritten
  case io(String)

  var description: String {
    switch self {
    case .alreadyClosed: return "FrameRecorder already closed"
    case .failedEarlier(let frames):
      return "recording failed earlier; frame \(frames + 1) is not written (salvage: frames.str1\(Str1Format.partialSuffix))"
    case .settingsNotWritten: return "recording settings have not been written"
    case .io(let msg): return msg
    }
  }
}

/// Durable STR1 recording writer — the Swift `RecordingWriter`:
/// writes `<dir>/frames.str1.partial`, renames to `<dir>/frames.str1` on a
/// healthy `close()`, and writes `<dir>/frames.str1.meta.json` on EVERY exit.
/// Durability contract mirrors Android: buffered writes, durable sync at most
/// once per `Str1Format.syncIntervalMs` while open, ALWAYS before the rename.
/// A recording failure must never crash the capture — failures are counted in
/// `stats` and surfaced through `close()` returning nil.
final class FrameRecorder {

  private(set) var stats = FrameRecorderStats()
  /// The path a healthy `close()` renames to (`frames.str1`).
  let finalPath: String
  /// The open artifact (`frames.str1.partial`) — the crash-salvage file.
  let partialPath: String
  /// The last failure description, for plugin logs (nil when healthy).
  private(set) var lastError: String?

  private let metaPath: String
  private var handle: FileHandle?
  private var buffer: [UInt8] = []
  private var frames = 0
  private var bytes: Int64 = 8
  private var settingsWritten = false
  private var closed = false
  /// A write failed mid-recording (a torn block): every later append refuses
  /// without writing — frames behind a tear would be unreadable.
  private var failed = false
  private var lastSyncMs: Double

  /// Opens the partial file and writes the 8-byte header + settings block
  /// + JSON settings object (Android: constructor + `writeSettings`; the
  /// JSON object is contract 4b, a version 6 addition — `i32` byte length
  /// then that many UTF-8 bytes, one object, keys a reader may ignore).
  /// A failure here means recording is unavailable — the caller treats nil
  /// as "not recording".
  init?(directory: String, settings: Str1Settings, headerJson: String) {
    finalPath = (directory as NSString).appendingPathComponent(Str1Format.fileName)
    partialPath = finalPath + Str1Format.partialSuffix
    metaPath = finalPath + ".meta.json"
    let fm = FileManager.default
    // A stale target must never survive as evidence for this new session.
    if fm.fileExists(atPath: finalPath) {
      do { try fm.removeItem(atPath: finalPath) } catch { return nil }
    }
    try? fm.removeItem(atPath: partialPath)
    guard fm.createFile(atPath: partialPath, contents: nil, attributes: nil) else { return nil }
    guard let h = FileHandle(forWritingAtPath: partialPath) else { return nil }
    handle = h
    lastSyncMs = Date().timeIntervalSince1970 * 1000.0
    do {
      var head = Str1ByteSink()
      head.u32(Str1Format.magic)
      head.u32(Str1Format.version)
      try h.write(contentsOf: Data(head.bytes))
      let settingsBytes = settings.encode()
      try h.write(contentsOf: Data(settingsBytes))
      bytes += Int64(settingsBytes.count)
      // VERSION 6 (contract 4b): the JSON settings object right after the
      // binary settings block.
      var json = Str1ByteSink()
      let jsonUtf8 = Array(headerJson.utf8)
      json.i32(Int32(jsonUtf8.count))
      json.raw(jsonUtf8)
      try h.write(contentsOf: Data(json.bytes))
      bytes += Int64(json.bytes.count)
      settingsWritten = true
      stats.bytesWritten = bytes
    } catch {
      stats.appendFailures += 1
      lastError = "recording open failed: \(error)"
      // Nil the handle (not just close it): this failable init is past full
      // initialization, so deinit runs and would close a second time.
      handle = nil
      h.closeFile()
      return nil
    }
  }

  deinit {
    handle?.closeFile()
  }

  /// Frames accepted so far (`frameCount()`).
  var frameCount: Int { frames }

  /// Append one framed + CRC'd frame block; returns the bytes appended to the
  /// stream (8-byte block header + block + 8-byte CRC, like Android).
  /// On ANY failure the partial block is discarded from the buffer, the
  /// failure is counted, and the writer refuses all later appends.
  @discardableResult
  func append(_ packet: FramePacketRecord) throws -> Int {
    if closed { throw FrameRecorderError.alreadyClosed }
    if failed {
      stats.appendFailures += 1
      throw FrameRecorderError.failedEarlier(frames: frames)
    }
    let bufferMark = buffer.count
    do {
      guard settingsWritten else { throw FrameRecorderError.settingsNotWritten }
      let block = try FrameBlockEncoder.encode(packet)
      let crc = Str1CRC32.checksum(block)
      var framed = Str1ByteSink()
      framed.i32(Int32(block.count))
      framed.i32(0) // reserved word, like Android's writeBlockHeader
      framed.raw(block)
      framed.i64(Int64(crc)) // i64 slot; CRC32 fits the low 32 bits
      buffer.append(contentsOf: framed.bytes)
      frames += 1
      bytes += 8 + Int64(block.count) + 8
      if buffer.count >= Str1Format.bufferBytes {
        try flushBuffer()
      }
      try maybeSync()
      stats.framesWritten = Int64(frames)
      stats.bytesWritten = bytes
      return 8 + block.count + 8
    } catch {
      // Nothing of this block may reach the file: rewind the in-memory
      // buffer to where this append started, then refuse everything after.
      if buffer.count > bufferMark {
        buffer.removeLast(buffer.count - bufferMark)
      }
      stats.appendFailures += 1
      failed = true
      lastError = "append failed at frame \(frames + 1): \(error)"
      throw error
    }
  }

  /// Close a HEALTHY recording: footer, durable sync, atomic rename to
  /// `frames.str1`, meta json. Returns the final path, or nil when the
  /// recording is incomplete/failed (the `.partial` is retained as salvage).
  /// Never throws — failures are counted in `stats.closeFailures`.
  @discardableResult
  func close() -> String? {
    if closed { return nil }
    closed = true
    if !stats.complete || !settingsWritten {
      stats.closeFailures += 1
      if failed {
        discardBufferAndCloseHandle() // a torn block's remainder must not land
      } else {
        closeHandleFlushing()
      }
      if lastError == nil {
        lastError = "recording is incomplete; retaining salvage only"
      }
      writeMeta(complete: false)
      return nil
    }
    do {
      var foot = Str1ByteSink()
      foot.u32(Str1Format.footer)
      buffer.append(contentsOf: foot.bytes)
      bytes += 4
      stats.bytesWritten = bytes
      try flushBuffer()
      handle?.synchronizeFile() // ALWAYS durable before the atomic rename
      handle?.closeFile()
      handle = nil
      let fm = FileManager.default
      if fm.fileExists(atPath: finalPath) {
        try fm.removeItem(atPath: finalPath)
      }
      try fm.moveItem(atPath: partialPath, toPath: finalPath)
      writeMeta(complete: true)
      return finalPath
    } catch {
      stats.closeFailures += 1
      closeHandleFlushing()
      lastError = "recording finalization failed: \(error)"
      writeMeta(complete: false)
      return nil
    }
  }

  /// Abandon the recording: keep the `.partial` as flagged salvage and write
  /// an incomplete meta json (Android `abort()` — flushes a HEALTHY buffer so
  /// the salvage recovers every byte, discards a torn one).
  func abort() {
    if closed { return }
    closed = true
    if failed {
      discardBufferAndCloseHandle()
    } else {
      closeHandleFlushing()
    }
    writeMeta(complete: false)
  }

  // MARK: internals

  private func flushBuffer() throws {
    if buffer.isEmpty { return }
    guard let h = handle else {
      throw FrameRecorderError.io("recording stream already closed")
    }
    try h.write(contentsOf: Data(buffer))
    buffer.removeAll(keepingCapacity: true)
  }

  /// Flush + force toward durable storage (Android `durableSync`).
  private func durableSync() throws {
    try flushBuffer()
    handle?.synchronizeFile()
    lastSyncMs = Date().timeIntervalSince1970 * 1000.0
  }

  /// At most one durable flush per interval (Android `maybeSync`).
  private func maybeSync() throws {
    let now = Date().timeIntervalSince1970 * 1000.0
    if now - lastSyncMs >= Str1Format.syncIntervalMs {
      try durableSync()
    }
  }

  /// Best-effort flush + close (Android `out.close()` on a healthy stream:
  /// the buffered frames reach the salvage file).
  private func closeHandleFlushing() {
    try? flushBuffer()
    handle?.synchronizeFile()
    handle?.closeFile()
    handle = nil
  }

  /// Close WITHOUT flushing: a torn block's buffered remainder must never
  /// reach the file (Android `closeDiscardingBuffer`).
  private func discardBufferAndCloseHandle() {
    buffer.removeAll(keepingCapacity: false)
    handle?.closeFile()
    handle = nil
  }

  /// The meta json beside the final file — byte-exact `writeMeta` keys:
  /// complete, frames, bytes, file, appendFailures, closeFailures.
  /// (No link JSON on iOS — Android appends its link only when linking.)
  private func writeMeta(complete: Bool) {
    let name = (complete ? finalPath : partialPath) as NSString
    var meta = "{"
    meta += "\"complete\":\(complete ? "true" : "false")"
    meta += ",\"frames\":\(frames)"
    meta += ",\"bytes\":\(bytes)"
    meta += ",\"file\":\"\(name.lastPathComponent)\""
    meta += ",\"appendFailures\":\(stats.appendFailures)"
    meta += ",\"closeFailures\":\(stats.closeFailures)"
    meta += "}"
    try? Data(meta.utf8).write(to: URL(fileURLWithPath: metaPath), options: .atomic)
  }
}
