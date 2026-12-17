/// Human-readable format documentation shipped inside every review bundle.
///
/// Kept separate from `review_bundle.dart` so the builder stays logic-only;
/// this file owns the exact wording an engineer or an AI agent reads when
/// they open the zip.
library;

/// Version of the review-bundle layout this app writes. Bump when the file
/// set or manifest shape changes in a breaking way.
const int reviewBundleFormatVersion = 1;

/// One-line documentation per bundle path, used to build the README's file
/// list. Keys are the exact zip paths (see `buildReviewBundle`).
const Map<String, String> reviewBundleFileDocs = {
  'README.txt': 'this file — purpose, privacy rules, and how to use it',
  'manifest.json':
      'machine-readable index: format version, creation time, app info, '
          'per-file byte counts + SHA-256 digests, omitted list',
  'scan.json':
      "the scan's metadata in the same shape the on-device store saves it "
          '(quality, gravity alignment, bounding box, planes, loop closure, '
          'calibration, diagnostics, processing metrics)',
  'report.json':
      'the post-capture report the in-app Report tab shows (session '
          'timings, frame counters, depth statistics, recommendations)',
  'diagnostics.json':
      'the raw native pipeline diagnostics reported at capture finish '
          '(counters, timings, voxel state), kept verbatim',
  'mesh.ply':
      "the scan's triangle mesh as a binary little-endian PLY — "
          'metres, right-handed, Y-up',
  'points.ply':
      "the scan's point cloud as a binary little-endian PLY, written by the "
          'same encoder as the point export — positions, colours, confidence, '
          'per-point sample_count and classification when the cloud carries '
          'them; present ONLY for a fused-voxels scan (whose points ARE the '
          'scan; every other cloud is the mesh\'s vertices, already in '
          'mesh.ply)',
  'measurements.json':
      'reference measurements the user recorded: the scale calibration '
          '(measured vs known length, error, date) and the accuracy-check '
          'spans with their role — control (used for the scale fit) or '
          'check (withheld, only tests it)',
  'primitives.json':
      'the versioned sidecar of fitted vector objects (planes) from the '
          'vectorize pass — class, fit residual, inliers and outline per '
          'object; present ONLY when the scan was fitted '
          '(vectorizePlanes ON)',
  'notes.txt': "the user's notes for this scan",
  'location.json':
      'GPS geotag of the scan — present ONLY when the user asked for '
          'location in this export',
};

/// Hint written into `measurements.json` when the scan carries no reference
/// measurements yet — it tells the user (and the reviewing agent) how one is
/// produced in-app.
const String reviewBundleMeasurementHint =
    'No reference measurements are recorded for this scan yet. To add one in '
    'Structura: open the scan in the viewer, pick the measure tool, measure '
    'the span between two points whose real-world length you know (a door '
    'frame, a tile, a tape-measured wall), and enter the known length. The '
    'measured-vs-reference pair is saved with the scan and will appear here.';

/// Builds the bundle's README.txt: what the bundle is, the file list with one
/// line each, the privacy statement, and the instructions a reviewing agent
/// should follow. Axis conventions are QUOTED from the model documentation
/// (lib/model/scan.dart), never paraphrased into something new.
///
/// [colourNote] is the scan's colour-estimate disclosure when the scan's
/// vertex colours were neutralised by estimate (null = "as seen" — the
/// README then carries no Colour section, exactly as before the feature).
String reviewBundleReadme({
  required List<String> included,
  required List<String> omitted,
  required bool locationIncluded,
  String? colourNote,
}) {
  final b = StringBuffer();
  b.writeln('Structura review bundle');
  b.writeln('=======================');
  b.writeln();
  b.writeln('A self-describing export of ONE scan from Structura (a phone');
  b.writeln('3D-scanning app for civil-engineering use), assembled so an');
  b.writeln('engineer or an AI agent can review scan quality and improve the');
  b.writeln('scanning algorithms. The bundle was built locally by the app on');
  b.writeln('the device that captured the scan; nothing is uploaded anywhere');
  b.writeln('by the app — the user handed this file over deliberately.');
  b.writeln();
  b.writeln('Files in this bundle');
  b.writeln('--------------------');
  for (final path in included) {
    b.writeln('${path.padRight(19)} ${reviewBundleFileDocs[path] ?? ''}');
  }
  b.writeln();
  b.writeln('manifest.json lists every other file with its byte count and');
  b.writeln('SHA-256 digest (it cannot digest itself) and records anything');
  b.writeln('expected but absent under "omitted". Verify digests before');
  b.writeln('drawing conclusions from the files.');
  b.writeln();
  if (omitted.isEmpty) {
    b.writeln('Nothing was omitted: every file a scan of this kind can carry');
    b.writeln('is in this bundle.');
  } else {
    b.writeln('Not in this bundle (exact reasons are in manifest.json):');
    for (final o in omitted) {
      b.writeln('  - $o');
    }
  }
  b.writeln();
  b.writeln('Privacy');
  b.writeln('-------');
  b.writeln('- NO camera frames and no STR1 frame recordings are included in');
  b.writeln('  a review bundle, ever. Structura does not read them for this');
  b.writeln('  export.');
  b.writeln('- GPS coordinates are included only when location.json is in');
  b.writeln(
    locationIncluded
        ? '  this bundle — and it IS present here '
            '(manifest.locationIncluded is true).'
        : '  this bundle. It is NOT present here '
            '(manifest.locationIncluded is false).',
  );
  b.writeln('- Everything else (mesh geometry, diagnostics, report, '
      'calibration, app/device info, user notes) is included exactly as the');
  b.writeln('  app measured it.');
  b.writeln();
  // The colour-estimate disclosure, present ONLY for scans whose vertex
  // colours were neutralised by the opt-in switch — a reviewing agent must
  // never read the estimated colours as measured appearance.
  if (colourNote != null) {
    b.writeln('Colour');
    b.writeln('------');
    b.writeln('- The vertex colours in mesh.ply are NOT the raw camera');
    b.writeln('  colours: they were NEUTRALISED BY ESTIMATE. $colourNote');
    b.writeln('- The uncorrected colours are not in this bundle (the raw');
    b.writeln('  capture artifacts stay on the device that scanned).');
    b.writeln();
  }
  b.writeln('How to use this bundle (for reviewing agents)');
  b.writeln('--------------------------------------------');
  b.writeln('- The mesh units are METRES. Start from diagnostics.json and');
  b.writeln('  report.json for the session facts: tracking time, lost-tracking');
  b.writeln('  transitions, acquired/integrated/dropped/failed frames, depth');
  b.writeln('  statistics, and the honest recommendations the app derived.');
  b.writeln('- measurements.json holds the reference measurements the user');
  b.writeln('  recorded — spans whose real length they know. Compare each');
  b.writeln('  reference length against the same span in mesh.ply to quantify');
  b.writeln('  scale error; the recorded factor (reference / measured) is the');
  b.writeln('  correction Structura already applied to the geometry. Spans');
  b.writeln('  with role "check" were WITHHELD from the scale fit and only');
  b.writeln('  test it (their difference and percent are stated; "checked"');
  b.writeln('  in the scaleFit entry needs at least two of them).');
  b.writeln('- Axis conventions, quoted from the model documentation');
  b.writeln('  (lib/model/scan.dart):');
  b.writeln();
  b.writeln("  MeshData: \"A triangle mesh in Structura's canonical form.");
  b.writeln('  Right-handed, Y-up, metres."');
  b.writeln();
  b.writeln("  ScanGeo: \"ARCore's world frame is gravity-aligned with an");
  b.writeln("  arbitrary yaw, defined at session start so that -Z points along");
  b.writeln("  the device's initial facing direction (projected to horizontal)");
  b.writeln("  and +X to its right.\" ... \"worldYawOffsetDegrees records the");
  b.writeln("  bearing of ARCore +X measured clockwise from East — derived from");
  b.writeln('  the compass heading at session start — which is the full');
  b.writeln('  ARCore-world → East-North-Up yaw alignment."');
  b.writeln();
  b.writeln("  Scan.gravityAligned: \"Whether the scan's Y axis has been aligned");
  b.writeln('  to gravity (from the sensor)." — recorded per scan in');
  b.writeln('  scan.json.');
  b.writeln();
  b.writeln('- Old scans may lack sections (no diagnostics, no loop closure,');
  b.writeln('  no calibration); manifest.json "omitted" says exactly what is');
  b.writeln('  missing and why.');
  return b.toString();
}
