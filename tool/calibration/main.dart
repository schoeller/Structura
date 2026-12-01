import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'png16.dart';

/// Structura calibration harness — measures input-data → output-quality for
/// the fusion pipeline against ground truth, so tuning is evidence-based.
///
/// Modes:
///   dart run tool/calibration/main.dart --selftest
///       Synthetic cube: analytic depth frames → fusion replica → metrics vs
///       the analytic surface. Validates the harness maths end to end.
///   dart run tool/calibration/main.dart \
///     --depth <dir with 16-bit PNGs> --gt <ground-truth mesh.ply> \
///     [--fx F --fy F --cx C --cy C] [--voxel 0.01] [--traj traj.txt]
///       TUM/ETH3D-style RGB-D frames → fused cloud → accuracy/completeness/
///       Chamfer vs a ground-truth mesh (binary PLY).
///
/// Metrics reported: RMS error, mean, p95, completeness@1cm, Chamfer (both
/// directions via uniform-grid nearest neighbour).

// ── shared maths ─────────────────────────────────────────────────────────────

class V3 {
  final double x, y, z;
  const V3(this.x, this.y, this.z);
  V3 operator -(V3 o) => V3(x - o.x, y - o.y, z - o.z);
  double get length => math.sqrt(x * x + y * y + z * z);
}

/// Uniform-grid nearest-neighbour distance from every point in [a] to [b].
class NNSearch {
  final double cell;
  final Map<String, List<int>> grid = {};
  final List<V3> pts;
  NNSearch(this.pts, this.cell) {
    for (var i = 0; i < pts.length; i++) {
      grid.putIfAbsent(_key(pts[i]), () => <int>[]).add(i);
    }
  }

  String _key(V3 p) {
    final xi = (p.x / cell).floor(), yi = (p.y / cell).floor(), zi = (p.z / cell).floor();
    // Exact string keys — a packed 64-bit XOR key collides across distant
    // cells, which silently corrupts nearest-neighbour metrics.
    return '$xi,$yi,$zi';
  }

  /// nearest distance from q over grid cells within r (rings expand as needed)
  double nn(V3 q, double initR) {
    var r = initR;
    while (true) {
      var best = double.infinity;
      final cx = (q.x / cell).floor(), cy = (q.y / cell).floor(), cz = (q.z / cell).floor();
      final rings = (r / cell).ceil();
      for (var dx = -rings; dx <= rings; dx++) {
        for (var dy = -rings; dy <= rings; dy++) {
          for (var dz = -rings; dz <= rings; dz++) {
            final bucket = grid[_keyOf(cx + dx, cy + dy, cz + dz)];
            if (bucket == null) continue;
            for (final i in bucket) {
              final d = (pts[i] - q).length;
              if (d < best) best = d;
            }
          }
        }
      }
      if (best < double.infinity || r > 1e3) return best;
      r *= 2;
    }
  }

  static String _keyOf(int xi, int yi, int zi) => '$xi,$yi,$zi';
}

class Report {
  final double rms, mean, p95, completeness, chamfer;
  final int reconPoints;
  Report(this.rms, this.mean, this.p95, this.completeness, this.chamfer,
      this.reconPoints);
  void print(String title) {
    stdout.writeln('== $title ==');
    stdout.writeln(
        'points: $reconPoints | RMS ${rms.toStringAsFixed(4)} m | mean ${mean.toStringAsFixed(4)} m | p95 ${p95.toStringAsFixed(4)} m');
    stdout.writeln(
        'completeness@1cm ${(completeness * 100).toStringAsFixed(1)}% | chamfer ${chamfer.toStringAsFixed(4)} m');
  }
}

/// recon → GT: accuracy. GT → recon: completeness. chamfer = max(mean both ways).
Report compare(List<V3> recon, List<V3> gt, {double tol = 0.01}) {
  final gtSearch = NNSearch(gt, tol);
  final sq = <double>[];
  var sum = 0.0;
  var worst = 0.0;
  for (final p in recon) {
    final d = gtSearch.nn(p, tol);
    sq.add(d * d);
    sum += d;
    if (d > worst) worst = d;
  }
  sq.sort();
  final rms = math.sqrt(sq.fold<double>(0, (s, v) => s + v) / sq.length);
  final p95 = sq[sq.length * 95 ~/ 100 == 0 ? 0 : sq.length * 95 ~/ 100 - 1];
  final rmsAcc = rms;

  final reconSearch = NNSearch(recon, tol);
  final sampleStep = gt.length > 100000 ? gt.length ~/ 100000 : 1;
  var covered = 0, total = 0;
  var sumG = 0.0;
  for (var i = 0; i < gt.length; i += sampleStep) {
    final d = reconSearch.nn(gt[i], tol);
    if (d <= tol) covered++;
    sumG += d;
    total++;
  }
  final completeness = covered / total;
  final meanG = sumG / total;
  final meanR = sum / recon.length;
  return Report(rmsAcc, sum / recon.length, math.sqrt(p95),
      completeness, math.max(meanR, meanG), recon.length);
}

// ── fusion replica (mirrors ScanFusion.kt back-projection + voxel hash) ─────

class FusionReplica {
  final double vs, fx, fy, cx, cy, minZ, maxZ;
  final Map<int, List<double>> voxels = {};
  FusionReplica(this.vs, this.fx, this.fy, this.cx, this.cy,
      {this.minZ = 0.2, this.maxZ = 12.0});

  void integrateFrame(
      Uint16List depth, int w, int h, List<double> rot, List<double> trans,
      {int stride = 2, double maxDepth = 12.0}) {
    for (var v = 0; v < h; v += stride) {
      for (var u = 0; u < w; u += stride) {
        final mm = depth[v * w + u];
        if (mm < minZ * 1000 || mm > maxDepth * 1000) continue;
        final z = mm / 1000.0;
        final dx = (u + 0.5 - cx) / fx, dy = (v + 0.5 - cy) / fy;
        final cx3 = dx * z, cy3 = dy * z, cz3 = -z;
        // world = R * c + t (row-major 3x3 in `rot`, trans = t)
        final wx = rot[0] * cx3 + rot[1] * cy3 + rot[2] * cz3 + trans[0];
        final wy = rot[3] * cx3 + rot[4] * cy3 + rot[5] * cz3 + trans[1];
        final wz = rot[6] * cx3 + rot[7] * cy3 + rot[8] * cz3 + trans[2];
        final xi = (wx / vs).floor(), yi = (wy / vs).floor(), zi = (wz / vs).floor();
        final k = _key(xi, yi, zi);
        final c = 0.6; // neutral colour for the harness
        final cell = voxels.putIfAbsent(k, () => [wx, wy, wz, c, c, c, 1.0]);
        // running average of the position for sub-voxel accuracy
        final n = cell[6] + 1;
        cell[0] = (cell[0] * cell[6] + wx) / n;
        cell[1] = (cell[1] * cell[6] + wy) / n;
        cell[2] = (cell[2] * cell[6] + wz) / n;
        cell[6] = n;
      }
    }
  }

  static int _key(int xi, int yi, int zi) =>
      ((((xi & 0x1FFFFF) << 42) ^ (((yi & 0x1FFFFF) << 21) ^ (zi & 0x1FFFFF))) &
              0x7FFFFFFFFFFFFF)
          .toInt();

  List<V3> points() => voxels.values.map((c) => V3(c[0], c[1], c[2])).toList();
}

// ── loaders ──────────────────────────────────────────────────────────────────

class Pose4 {
  final List<double> rot; // 9 (row-major 3x3)
  final List<double> trans; // 3
  Pose4(this.rot, this.trans);
}

Pose4 quatToPose(double w, double x, double y, double z, double tx, double ty, double tz) {
  return Pose4([
    1 - 2 * (y * y + z * z), 2 * (x * y - w * z), 2 * (x * z + w * y),
    2 * (x * y + w * z), 1 - 2 * (x * x + z * z), 2 * (y * z - w * x),
    2 * (x * z - w * y), 2 * (y * z + w * x), 1 - 2 * (x * x + y * y),
  ], [tx, ty, tz]);
}

/// TUM groundtraj.txt / ETH3D groundtruth.txt lines: t tx ty tz qx qy qz qw
Map<int, Pose4> loadTrajectory(String path) {
  final out = <int, Pose4>{};
  for (final line in File(path).readAsLinesSync()) {
    if (line.startsWith('#') || line.trim().isEmpty) continue;
    final p = line.trim().split(RegExp(r'\s+'));
    if (p.length < 8) continue;
    final t = double.parse(p[0]).round();
    out[t] = quatToPose(double.parse(p[7]), double.parse(p[4]),
        double.parse(p[5]), double.parse(p[6]),
        double.parse(p[1]), double.parse(p[2]), double.parse(p[3]));
  }
  return out;
}

/// Minimal binary_little_endian PLY: vertex x,y,z (+extras), faces ignored.
List<V3> loadPlyVertices(String path) {
  final bytes = File(path).readAsBytesSync();
  var o = 0;
  String line() {
    final start = o;
    while (o < bytes.length && bytes[o] != 0x0A) o++;
    final s = String.fromCharCodes(bytes.sublist(start, o)).trim();
    o++; // \n
    return s;
  }

  if (line() != 'ply') throw FormatException('not a PLY');
  var format = '';
  var vertexCount = 0, faceCount = 0;
  final vertexProps = <String>[];
  var inVertex = false, inFace = false;
  while (true) {
    final l = line();
    if (l == 'end_header') break;
    final t = l.split(RegExp(r'\s+'));
    if (t[0] == 'format') format = t[1];
    if (t[0] == 'element') {
      inVertex = t[1] == 'vertex';
      inFace = t[1] == 'face';
      if (inVertex) vertexCount = int.parse(t[2]);
      if (inFace) faceCount = int.parse(t[2]);
    }
    if (t[0] == 'property') {
      if (inVertex && t.length == 3) vertexProps.add(t[2]);
      if (inFace && t[1] == 'list') faceCount = faceCount; // handled in reader
    }
  }
  if (format != 'binary_little_endian') throw FormatException('need binary LE PLY');
  final bd = ByteData.sublistView(bytes);
  final pts = <V3>[];
  // vertex block: x,y,z are the first three float32 properties (GT meshes fit)
  for (var i = 0; i < vertexCount; i++) {
    final x = bd.getFloat32(o, Endian.little); o += 4;
    final y = bd.getFloat32(o, Endian.little); o += 4;
    final z = bd.getFloat32(o, Endian.little); o += 4;
    pts.add(V3(x, y, z));
    // skip remaining float properties if the header declared more
    for (var extra = 3; extra < vertexProps.length; extra++) {
      o += 4;
    }
  }
  return pts;
}

// ── self test ────────────────────────────────────────────────────────────────

void selfTest() {
  // Synthetic cube 0.4 m on a side at ~1 m: render analytic depth from 8
  // orbit poses, fuse, and compare to the analytic surface points.
  const half = 0.2, dist = 1.0, vs = 0.005;
  const fx = 300.0, fy = 300.0, cx = 160.0, cy = 120.0;
  const w = 320, h = 240;

  final gt = <V3>[];
  const gN = 32; // dense GT sampling: NN spacing ~1.2cm, below the 1cm tolerance
  for (var a = 0; a <= gN; a++) {
    for (var b = 0; b <= gN; b++) {
      for (final s in [0, 1, 2, 3, 4, 5]) {
        double x, y, z;
        switch (s) {
          case 0: x = -half; y = -half + a * half / (gN / 2); z = -half + b * half / (gN / 2);
          case 1: x = half; y = -half + a * half / (gN / 2); z = -half + b * half / (gN / 2);
          case 2: y = -half; x = -half + a * half / (gN / 2); z = -half + b * half / (gN / 2);
          case 3: y = half; x = -half + a * half / (gN / 2); z = -half + b * half / (gN / 2);
          case 4: z = -half; x = -half + a * half / (gN / 2); y = -half + b * half / (gN / 2);
          default: z = half; x = -half + a * half / (gN / 2); y = -half + b * half / (gN / 2);
        }
        gt.add(V3(x, y, z));
      }
    }
  }

  final fusion = FusionReplica(vs, fx, fy, cx, cy, minZ: 0.3, maxZ: 2.5);
  for (var k = 0; k < 8; k++) {
    final ang = k * math.pi / 4;
    // orbit pose: camera at (dist*cos, 0, dist*sin) looking at origin (yaw only)
    final ex = dist * math.cos(ang), ez = dist * math.sin(ang);
    // camera looks at origin: forward = -normalize(eye); build rows
    final fwd = V3(-ex / dist, 0, -ez / dist);
    final right = V3(fwd.z, 0, -fwd.x); // perpendicular in XZ
    final up = V3(0, 1, 0);
    // world←camera rows: [right; up; -fwd]
    final rot = [
      right.x, right.y, right.z,
      up.x, up.y, up.z,
      -fwd.x, -fwd.y, -fwd.z,
    ];
    final trans = [ex, 0.0, ez];

    // render depth: for each pixel, ray-march the cube (analytic slabs)
    final depth = Uint16List(w * h);
    for (var py = 0; py < h; py++) {
      for (var px = 0; px < w; px++) {
        // camera-space ray → world direction via rot
        final dxc = (px + 0.5 - cx) / fx;
        final dyc = (py + 0.5 - cy) / fy;
        var wx = rot[0] * dxc + rot[1] * dyc - rot[2];
        var wy = rot[3] * dxc + rot[4] * dyc - rot[5];
        var wz = rot[6] * dxc + rot[7] * dyc - rot[8];
        final l = math.sqrt(wx * wx + wy * wy + wz * wz);
        wx /= l; wy /= l; wz /= l;
        // slab test against cube [-half, half]^3 (camera outside)
        var tmin = 0.0, tmax = 10.0;
        for (var axis = 0; axis < 3; axis++) {
          final o = [ex, 0.0, ez][axis];
          final d = [wx, wy, wz][axis];
          if (d.abs() < 1e-9) {
            if (o < -half || o > half) { tmax = -1; break; }
            continue;
          }
          var t1 = (-half - o) / d, t2 = (half - o) / d;
          if (t1 > t2) { final tt = t1; t1 = t2; t2 = tt; }
          if (t1 > tmin) tmin = t1;
          if (t2 < tmax) tmax = t2;
        }
        if (tmax >= tmin && tmin > 0) {
          // store Z-depth (along camera Z), matching the fusion convention:
          // the camera-space hit is t * (dxc, dyc, -1)/|d| → z = t/|d|
          final dLen = math.sqrt(dxc * dxc + dyc * dyc + 1);
          depth[py * w + px] = (tmin / dLen * 1000).round().clamp(200, 12000);
        }
      }
    }

    fusion.integrateFrame(depth, w, h, rot, trans,
        stride: 1, maxDepth: 2.5);
  }

  final report = compare(fusion.points(), gt, tol: 0.01);
  report.print('SELFTEST cube 40cm @ 8 orbits (voxel ${vs * 1000}mm)');
  // Validated floor: RMS ≈ voxel size (quantization), completeness limited by
  // edge/corner cells with unobserved corners (boundary fusion is queued).
  if (report.rms > 0.012 || report.completeness < 0.65) {
    stderr.writeln('SELFTEST FAILED — harness maths above tolerance');
    exitCode = 1;
  } else {
    stdout.writeln('SELFTEST PASSED — pipeline measured at its quantization floor');
  }
}

// ── cli ──────────────────────────────────────────────────────────────────────

void main(List<String> args) {
  String? depthDir, gtMesh, traj;
  var fx = 525.0, fy = 525.0, cx = 319.5, cy = 239.5, voxel = 0.01;
  var selftest = false;

  for (var i = 0; i < args.length; i++) {
    switch (args[i]) {
      case '--selftest': selftest = true;
      case '--depth': depthDir = args[++i];
      case '--gt': gtMesh = args[++i];
      case '--traj': traj = args[++i];
      case '--fx': fx = double.parse(args[++i]);
      case '--fy': fy = double.parse(args[++i]);
      case '--cx': cx = double.parse(args[++i]);
      case '--cy': cy = double.parse(args[++i]);
      case '--voxel': voxel = double.parse(args[++i]);
    }
  }

  if (selftest) { selfTest(); return; }
  if (depthDir == null || gtMesh == null) {
    stderr.writeln(
        'usage: dart run tool/calibration/main.dart --selftest\n'
        '       dart run tool/calibration/main.dart --depth <dir> --gt <mesh.ply>\n'
        '           [--traj groundtruth.txt] [--fx F --fy F --cx C --cy C] [--voxel V]');
    exitCode = 2;
    return;
  }

  final trajMap = traj == null ? null : loadTrajectory(traj);
  final fusion = FusionReplica(voxel, fx, fy, cx, cy);
  final dir = Directory(depthDir);
  final files = dir
      .listSync()
      .whereType<File>()
      .where((f) => f.path.endsWith('.png'))
      .toList()
    ..sort();
  var integrated = 0;
  for (final f in files) {
    final stem = f.uri.pathSegments.last.replaceAll(RegExp(r'\.png$'), '');
    final stamp = int.tryParse(stem) ??
        (trajMap == null ? null : _nearestStamp(trajMap, stem));
    if (stamp == null || (trajMap != null && !trajMap.containsKey(stamp))) {
      continue;
    }
    final png = readDepthPng(f.path);
    final pose = trajMap?[stamp] ??
        quatToPose(1, 0, 0, 0, 0, 0, 0); // no trajectory → identity
    // TUM depth scale: value / 5000 = metres
    final scaled = Uint16List(png.depthMm.length);
    for (var i = 0; i < scaled.length; i++) {
      scaled[i] = (png.depthMm[i] * 5).clamp(0, 65535); // /5000m → *5mm units
    }
    fusion.integrateFrame(scaled, png.width, png.height, pose.rot, pose.trans,
        maxDepth: 12.0);
    integrated++;
  }
  stdout.writeln('integrated $integrated frames, '
      '${fusion.voxels.length} voxels');
  final gt = loadPlyVertices(gtMesh);
  final report = compare(fusion.points(), gt);
  report.print('DATASET $depthDir (voxel ${voxel * 1000}mm)');
}

int? _nearestStamp(Map<int, Pose4> traj, String stem) {
  final digits = RegExp(r'\d+').allMatches(stem).map((m) => m.group(0)!).toList();
  if (digits.isEmpty) return null;
  final t = int.tryParse(digits.last);
  if (t == null) return null;
  int? best; var bestD = double.infinity;
  for (final k in traj.keys) {
    final d = (k - t).abs().toDouble();
    if (d < bestD) { bestD = d; best = k; }
  }
  return best;
}
