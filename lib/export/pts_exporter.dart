import 'dart:typed_data';

import '../model/scan.dart';

/// ASCII PTS point-cloud writer (the Leica PTS/PTX text family).
///
/// Layout, one decision per line (PTS has no published standard — this file
/// follows the de-facto family conventions and names the reader evidence for
/// every choice that could go either way):
///
///  * line 1: the point count;
///  * then one line per point, space separated, **in metres** (the app's
///    canonical unit — the same coordinates the LAS and E57 writers emit,
///    in the scan's AR world frame):
///    `x y z intensity [r g b]` with 6-decimal coordinates (micrometre
///    resolution, the same fixed-point style as the OBJ writer), intensity
///    and colour as integers 0–255. The column count is detected by readers
///    from the FIRST data line and applies to the whole file, so it never
///    varies between lines: a cloud with vertex colours writes 7 columns,
///    a cloud without them writes 4 (`x y z i`).
///  * then a trailing `//` provenance comment block (unit, colour presence,
///    cloud origin when the scan states one, intensity presence).
///
/// Why the comments come AFTER the points, not between the header and the
/// data: the PTS-family "metadata lines after the count" convention is only
/// tolerated by readers that skip unparseable lines. Open3D's PTS reader
/// (cpp/open3d/io/file_format/FilePTS.cpp, verified against the installed
/// 0.20.0 build) reads the count, detects the column layout from line 2 and
/// then reads exactly `count` lines — ANY line in between fails the whole
/// file ("Read PTS failed: unknown pts format"). CloudCompare's ASCII filter
/// (which registers `.pts`) skips `//`-comment lines wherever they occur
/// (AsciiOpenDlg/AsciiFilter, master 2026), so a trailing block survives both,
/// while an in-header block breaks Open3D — and "other programs read the
/// files correctly" is the point of this export. R28 in DECISIONS.md.
///
/// Provenance and honesty, same rules as the LAS and PLY writers: the origin
/// line is written only when [Scan.pointCloudOrigin] states where the saved
/// cloud comes from — an unknown origin stays unknown, nothing is guessed,
/// and everything except the missing origin line is byte-identical. The
/// scan's geotag is NOT written: PTS has no CRS slot, so claiming one would
/// be a lie; the coordinates stay in the scan's local frame (as LAS without
/// a CRS VLR).
///
/// Intensity: PTS files conventionally carry an intensity column, and
/// Open3D's own PTS writer emits intensity `0.0` for colour-bearing clouds
/// with no intensity — 0 is the family's "none". This writer mirrors the
/// LAS exporter's mapping exactly ([PointCloud.confidence] scaled into the
/// column whenever the cloud carries the buffer) and
/// writes **0** when there is none, never a faked plausible value; the
/// comment block states `intensity: none` vs `intensity: confidence 0-255`
/// so the absence is readable in the file. The 0–255 range matches the
/// colour columns on the same line (CloudCompare's importer auto-detects
/// colour columns by integer values ≤ 255).
///
/// Determinism: no [Random], no wall clock — re-exporting one scan produces
/// byte-identical files.
const ptsFileExtension = 'pts';

/// Encodes a scan's points as an ASCII PTS file.
///
/// Source points: the scan's cloud when it exists (non-empty), otherwise the
/// mesh vertices — the same selection as the LAS writer. A single
/// non-finite coordinate fails with a typed [ArgumentError] (the same guard
/// as the LAS and E57 exporters) instead of writing `NaN` lines.
String encodePtsPointCloud(Scan scan) {
  // --- source points: the fused cloud when it exists, else mesh vertices ---
  final cloud = scan.pointCloud;
  final Float32List pos;
  final Uint8List col;
  final Float32List? conf;
  final int count;
  if (cloud != null && cloud.count > 0) {
    pos = cloud.positions;
    col = cloud.colors;
    conf = cloud.confidence;
    count = cloud.count;
  } else {
    pos = scan.mesh.positions;
    col = scan.mesh.colors;
    conf = null;
    count = scan.mesh.vertexCount;
  }

  // --- finiteness guard (before any formatting) -----------------------------
  for (var i = 0; i < count; i++) {
    final x = pos[i * 3], y = pos[i * 3 + 1], z = pos[i * 3 + 2];
    if (!x.isFinite || !y.isFinite || !z.isFinite) {
      throw ArgumentError(
        'PTS export requires finite coordinates '
        '(found NaN/infinity at point $i in the scan geometry)',
      );
    }
  }

  // --- colour is a file-level property: either every point has it or the ---
  // --- file has no colour columns at all (readers detect the layout once) ---
  // The colour buffer is RGBA (4 bytes / point), like the mesh's.
  final hasColor = count > 0 && col.length >= count * 4;
  // Same rule as the LAS intensity field and the PLY confidence comment: the
  // confidence buffer carries the values when it is present and covers the
  // cloud; there is no origin-based second-guessing.
  final hasConfidence = conf != null && conf.length >= count;

  final out = StringBuffer()..writeln(count);
  for (var i = 0; i < count; i++) {
    out
      ..write(_f(pos[i * 3]))
      ..write(' ')
      ..write(_f(pos[i * 3 + 1]))
      ..write(' ')
      ..write(_f(pos[i * 3 + 2]));
    final c = (conf != null && i < conf.length) ? conf[i] : 0.0;
    out
      ..write(' ')
      ..write((c.clamp(0, 1) * 255).round());
    if (hasColor) {
      out
        ..write(' ')
        ..write(col[i * 4])
        ..write(' ')
        ..write(col[i * 4 + 1])
        ..write(' ')
        ..write(col[i * 4 + 2]);
    }
    out.writeln();
  }

  // --- provenance comment block (see the class doc for why it trails) -------
  out
    ..writeln('// Structura point cloud')
    ..writeln('// unit: metre')
    ..writeln('// colour: ${hasColor ? 'rgb' : 'none'}')
    ..writeln(
      '// intensity: ${hasConfidence ? 'confidence 0-255' : 'none'}',
    );
  final origin = scan.pointCloudOrigin;
  if (origin != null) {
    out.writeln('// origin: ${origin.wireName}');
  }
  return out.toString();
}

/// Fixed-point metres with micrometre resolution (the OBJ writer's style).
String _f(num v) => v.toStringAsFixed(6);
