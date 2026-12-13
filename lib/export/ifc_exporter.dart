import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import '../model/scan.dart';
import '../vectorize/plane_objects.dart';
import '../vectorize/persistence.dart';

/// IFC 4x3 (schema `IFC4X3_ADD2`) writer for the scan's structural planes —
/// an ISO 10303-21 STEP physical file that CAD/BIM tools (Revit, FreeCAD,
/// BIMvision, IfcOpenShell) open natively.
///
/// Structure: IfcProject (metre + radian SI units in an IfcUnitAssignment)
/// → IfcSite (RefLatitude / RefLongitude as IfcCompoundPlaneAngleMeasure and
/// RefElevation — only when the scan is geotagged and the caller passed
/// `includeLocation: true`; otherwise the site is skipped and the building
/// hangs straight off the project) → IfcBuilding →
/// IfcBuildingStorey (level 0) → one IfcBuildingElementProxy per
/// [ScanPlaneInfo] (simple `Tag`/`Name`/`ObjectType` identification, no
/// classification relationships) held together by IfcRelAggregates and one
/// IfcRelContainedInSpatialStructure.
///
/// With fitted vector objects on the scan ([Scan.primitives],
/// `vectorizePlanes` ON), each object ALSO exports as its own element with a
/// 0.02 m thick brep built from its outline, mapped by class (verified
/// against IFC4X3_ADD2 with IfcOpenShell):
///
///   • ground  → IfcSlab, PredefinedType .FLOOR.
///   • wall    → IfcWall, PredefinedType .STANDARD.
///   • sheetPile → IfcPile, PredefinedType .USERDEFINED., ObjectType
///     'Sheet pile'. IfcPileTypeEnum has NO sheet-pile value in IFC4 or
///     IFC4x3 (BORED, COHESION, DRIVEN, FRICTION, JETGROUTING, SUPPORT,
///     USERDEFINED, NOTDEFINED — a STEEL keyword is rejected by the
///     schema), so the meaning travels in ObjectType and the predefined
///     type stays USERDEFINED. Documented in DECISIONS.md.
///   • road    → IfcRoad, PredefinedType .USERDEFINED., ObjectType 'Road'.
///     IfcRoad exists in IFC4X3_ADD2 as an IfcFacility, and IFC4x3 widened
///     IfcRelContainedInSpatialStructure.RelatedElements to SET OF
///     IfcProduct, so a geometric IfcRoad contained in the storey is
///     schema-valid (validated with IfcOpenShell).
///   • ceiling → IfcSlab, PredefinedType .ROOF. ROOF is a member of
///     IfcSlabTypeEnum in IFC4X3_ADD2 (validated with IfcOpenShell: the
///     enum lists APPROACH_SLAB, BASESLAB, FLOOR, LANDING, PAVING, ROOF,
///     SIDEWALK, TRACKSLAB, WEARING, USERDEFINED, NOTDEFINED, and a
///     .ROOF. slab opens and round-trips clean) — a scanned ceiling slab
///     reads in BIM tools as the surface the room hangs under.
///   • unclassifiedPlane → IfcBuildingElementProxy, PredefinedType
///     .USERDEFINED., ObjectType 'Structura unclassified plane'.
///
/// Geometry: each plane becomes a 0.05 m thick solid prism along its normal,
/// written as an IfcFacetedBrep — an IfcClosedShell of IfcFace /
/// IfcFaceOuterBound / IfcPolyLoop with fan-triangulated caps and one quad per
/// boundary edge. Chosen over the IfcExtrudedAreaSolid route (IfcArbitrary-
/// ClosedProfileDef + sweep) because that solid's WHERE rule requires
/// `ExtrudedDirection.DirectionRatios[3] > 0`, which floors and ceilings
/// (normal ±Y, so Z ratio = 0) violate; the explicit brep is valid for every
/// orientation and keeps every IfcCartesianPoint in world coordinates, so the
/// export diffs cleanly against the capture. The boundary polygon is used when
/// the scan recorded one (≥3 vertices), else the extent rectangle built on the
/// plane around the centre — the same construction as the DXF exporter.
///
/// Everything is deterministic: entity ids `#1..N` in creation order, IFC
/// GUIDs derived from a stable FNV-1a hash of [Scan.id] (never [Random]),
/// timestamps from [Scan.createdAt].
///
/// [includeLocation] gates the geotag, exactly like the PDF report and the
/// review bundle (default FALSE): when it is off — or the scan carries no
/// geotag — no IfcSite is written and the building hangs straight off the
/// project, so the file's spatial structure holds no position on Earth.
///
/// Standing (R20): the fitted vector objects are written only when they stand
/// firm — objects with no standing (provisional live fits) are written as
/// before. Doubtful objects are left out unless [includeDoubtful] is set, and
/// then each carries an `IfcPropertySet` named 'Structura plane standing'
/// (IfcRelDefinesByProperties, the standard Pset route BIM tools read) with
/// two `IfcPropertySingleValue`s: `Standing` = IFCLABEL('doubtful') and
/// `DoubtReason` = the dominating thin-support reason, so the doubt travels
/// in the file instead of silently disappearing or passing as firm.
Uint8List encodeIfcPlanes(
  Scan scan, {
  bool includeLocation = false,
  bool includeDoubtful = false,
}) {
  final w = _StepWriter();

  // Context: one model 3D representation context, metre/radian SI units.
  final origin = w.add('IFCCARTESIANPOINT', '(${_r(0)},${_r(0)},${_r(0)})');
  final identity = w.add('IFCAXIS2PLACEMENT3D', '$origin,\$,\$');
  // TrueNorth is a 2D direction in the context's x-y plane (the IFC
  // where-rule requires exactly 2 ratios); (0,1) = +Y is north, the
  // default when the element is omitted.
  final north = w.add('IFCDIRECTION', '(${_r(0)},${_r(1)})');
  final metre = w.add('IFCSIUNIT', '*,.LENGTHUNIT.,\$,.METRE.');
  final radian = w.add('IFCSIUNIT', '*,.PLANEANGLEUNIT.,\$,.RADIAN.');
  final units = w.add('IFCUNITASSIGNMENT', '($metre,$radian)');
  final model = w.add(
    'IFCGEOMETRICREPRESENTATIONCONTEXT',
    "\$,'Model',3,${_r(1e-5)},$identity,$north",
  );
  final project = w.add(
    'IFCPROJECT',
    "'${_guid(scan.id, 'project')}',\$,'Structura',\$, \$,\$,\$,($model),"
        '$units',
  );

  // Spatial hierarchy: site only when the scan is geotagged AND the caller
  // opted in to exporting its location, then building, then level 0.
  final String building;
  final String buildingPlacement;
  if (scan.geo != null && includeLocation) {
    final geo = scan.geo!;
    final sitePlacement = w.add('IFCLOCALPLACEMENT', '\$,$identity');
    final site = w.add(
      'IFCSITE',
      "'${_guid(scan.id, 'site')}',\$,'Site',\$, \$,$sitePlacement,\$,\$,"
          '.ELEMENT.,${_compoundAngle(geo.latitude)},'
          '${_compoundAngle(geo.longitude)},${_r(geo.altitude)},\$, \$',
    );
    buildingPlacement = w.add('IFCLOCALPLACEMENT', '$sitePlacement,$identity');
    building = _building(w, scan, buildingPlacement);
    w.add(
      'IFCRELAGGREGATES',
      "'${_guid(scan.id, 'rel-project-site')}',\$,'Project container',\$, "
          '$project,($site)',
    );
    w.add(
      'IFCRELAGGREGATES',
      "'${_guid(scan.id, 'rel-site-building')}',\$,'Site container',\$, "
          '$site,($building)',
    );
  } else {
    buildingPlacement = w.add('IFCLOCALPLACEMENT', '\$,$identity');
    building = _building(w, scan, buildingPlacement);
    w.add(
      'IFCRELAGGREGATES',
      "'${_guid(scan.id, 'rel-project-building')}',\$,'Project container',\$, "
          '$project,($building)',
    );
  }
  final storeyPlacement =
      w.add('IFCLOCALPLACEMENT', '$buildingPlacement,$identity');
  final storey = w.add(
    'IFCBUILDINGSTOREY',
    "'${_guid(scan.id, 'storey')}',\$,'Level 0',\$, \$,$storeyPlacement,\$,\$,"
        '.ELEMENT.,\$, \$,\$',
  );
  w.add(
    'IFCRELAGGREGATES',
    "'${_guid(scan.id, 'rel-building-storey')}',\$,'Building storeys',\$, "
        '$building,($storey)',
  );

  // One IfcBuildingElementProxy per DETECTED plane, in scan order. When the
  // scan carries fitted vector objects they already describe the same
  // surfaces with a class and an outline, so the detected planes are omitted:
  // exporting both would show every surface twice.
  final proxies = <String>[];
  final hasVectorObjects = (scan.primitives ?? const []).isNotEmpty;
  for (var i = 0; !hasVectorObjects && i < scan.planes.length; i++) {
    final p = scan.planes[i];
    final boundary = _planeBoundary(p); // world-space xyz vertices
    final n = _normalized(p.nx, p.ny, p.nz);
    final brep = _slabBrep(w, boundary, n, _slab);
    final placement = w.add('IFCLOCALPLACEMENT', '$storeyPlacement,$identity');
    final shape =
        w.add('IFCSHAPEREPRESENTATION', "$model,'Body','Brep',($brep)");
    final productShape = w.add('IFCPRODUCTDEFINITIONSHAPE', "\$,\$,($shape)");
    proxies.add(
      w.add(
        'IFCBUILDINGELEMENTPROXY',
        "'${_guid(scan.id, 'plane$i')}',\$,'${_s(p.surfaceKind)}',\$, "
            "'Structura plane',$placement,$productShape,"
            "'plane-${i + 1}',.USERDEFINED.",
      ),
    );
  }

  // Fitted vector objects (vectorizePlanes ON): one element per object with
  // its own 0.02 m brep, mapped by class (see the library doc). Contained in
  // the SAME storey as the plane proxies — RelatedElements is SET OF
  // IfcProduct in IFC4X3_ADD2, so the facility-typed IfcRoad fits too.
  // Standing (R20): doubtful objects are skipped unless [includeDoubtful],
  // and then carry the standing/reason property set.
  final objects = scan.primitives ?? const <PrimitiveObject>[];
  for (var i = 0; i < objects.length; i++) {
    final o = objects[i];
    if (o.outline.length < 3) continue; // cannot close a solid — skip
    final doubtful = planeStanding(o) == PlaneStanding.doubtful;
    if (doubtful && !includeDoubtful) continue; // left out by default
    final boundary = [
      for (final p in o.outline) <double>[p.x, p.y, p.z],
    ];
    final n = _normalized(o.normal.x, o.normal.y, o.normal.z);
    final brep = _slabBrep(w, boundary, n, _vectorSlab);
    final placement = w.add('IFCLOCALPLACEMENT', '$storeyPlacement,$identity');
    final shape =
        w.add('IFCSHAPEREPRESENTATION', "$model,'Body','Brep',($brep)");
    final productShape = w.add('IFCPRODUCTDEFINITIONSHAPE', "\$,\$,($shape)");
    final guid = _guid(scan.id, 'vector$i');
    final tag = _s(o.id.isEmpty ? 'vector-${i + 1}' : o.id);
    final label = _s('Structura vector plane');
    // (entity keyword, objectType, predefinedType) per class; the proxy is
    // the safe fallback for any class this export does not know.
    final (keyword, objectType, predefined) = switch (o.cls) {
      VectorClass.ground => ('IFCSLAB', 'Ground', '.FLOOR.'),
      VectorClass.ceiling => ('IFCSLAB', 'Ceiling', '.ROOF.'),
      VectorClass.wall => ('IFCWALL', 'Wall', '.STANDARD.'),
      VectorClass.sheetPile => (
        'IFCPILE',
        'Sheet pile',
        '.USERDEFINED.',
      ),
      VectorClass.road => ('IFCROAD', 'Road', '.USERDEFINED.'),
      VectorClass.unclassifiedPlane => (
        'IFCBUILDINGELEMENTPROXY',
        'Structura unclassified plane',
        '.USERDEFINED.',
      ),
    };
    final args = switch (keyword) {
      // IfcPile carries ConstructionType after PredefinedType.
      'IFCPILE' =>
        "'$guid',\$,'$label',\$,'${_s(objectType)}',$placement,"
            '$productShape,$tag,$predefined,\$',
      // IfcRoad is an IfcFacility: LongName + CompositionType before the
      // predefined type.
      'IFCROAD' =>
        "'$guid',\$,'$label',\$,'${_s(objectType)}',$placement,"
            '$productShape,\$,\$,$predefined',
      _ =>
        "'$guid',\$,'$label',\$,'${_s(objectType)}',$placement,"
            '$productShape,$tag,$predefined',
    };
    proxies.add(w.add(keyword, args));
    if (doubtful) _writeDoubtfulStanding(w, scan, i, proxies.last, o);
  }
  // IfcRelContainedInSpatialStructure needs ≥1 related element, so a scan with
  // no planes simply omits the relationship.
  if (proxies.isNotEmpty) {
    w.add(
      'IFCRELCONTAINEDINSPATIALSTRUCTURE',
      "'${_guid(scan.id, 'rel-contained')}',\$,'Storey contents',\$,"
          '(${proxies.join(',')}),$storey',
    );
  }

  // STEP envelope with a stable timestamp from the capture itself. The
  // FILE_DESCRIPTION free text also states where the scan's saved point
  // cloud comes from, when the scan records an origin (this file exports
  // PLANES, not the cloud — the sentence keeps a reader from assuming the
  // point cloud travelled with it). Unknown origin → the line is unchanged.
  final created = scan.createdAt.toUtc();
  String two(int v) => v.toString().padLeft(2, '0');
  final ts = '${created.year.toString().padLeft(4, '0')}-'
      '${two(created.month)}-${two(created.day)}'
      'T${two(created.hour)}:${two(created.minute)}:${two(created.second)}';
  final cloudOrigin = scan.pointCloudOrigin;
  final fileDescription = cloudOrigin == null
      ? 'Structura structural planes as $_slab m solids'
      : 'Structura structural planes as $_slab m solids. '
          'Saved point cloud (not in this file): '
          '${cloudOrigin.sentence(count: scan.pointCloud?.count ?? 0, confidence: cloudOrigin == PointCloudOrigin.lastFrameDepth)}';
  final step = StringBuffer()
    ..writeln('ISO-10303-21;')
    ..writeln('HEADER;')
    ..writeln("FILE_DESCRIPTION(('$fileDescription'),'2;1');")
    ..writeln(
        "FILE_NAME('${_s('Structura ${scan.name}.ifc')}','$ts',('Structura'),"
        "(''),'Structura','Structura','');")
    ..writeln("FILE_SCHEMA(('IFC4X3_ADD2'));")
    ..writeln('ENDSEC;')
    ..writeln('DATA;')
    ..write(w.body())
    ..writeln('ENDSEC;')
    ..writeln('END-ISO-10303-21;');
  return ascii.encode(step.toString());
}

/// Slab thickness of the extruded plane solids, in metres.
const double _slab = 0.05;

/// The standing property set for a doubtful vector object written on request
/// (R20): the standard IFC property route — IfcRelDefinesByProperties →
/// IfcPropertySet 'Structura plane standing' with two IfcPropertySingleValue
/// properties, `Standing` (always 'doubtful' — the element's support is thin)
/// and `DoubtReason` (the one dominating reason, e.g. 'only 162 points').
/// Deterministic ids from the object's index, exactly like the elements.
void _writeDoubtfulStanding(
  _StepWriter w,
  Scan scan,
  int objectIndex,
  String element,
  PrimitiveObject o,
) {
  final standing = w.add(
    'IFCPROPERTYSINGLEVALUE',
    "'Standing',\$,IFCLABEL('doubtful'),\$",
  );
  final reason = w.add(
    'IFCPROPERTYSINGLEVALUE',
    "'DoubtReason',\$,IFCLABEL('${_s(planeStandingDoubtReason(o))}'),\$",
  );
  final pset = w.add(
    'IFCPROPERTYSET',
    "'${_guid(scan.id, 'pset-standing$objectIndex')}',\$,"
        "'Structura plane standing',\$,($standing,$reason)",
  );
  w.add(
    'IFCRELDEFINESBYPROPERTIES',
    "'${_guid(scan.id, 'rel-standing$objectIndex')}',\$,'Standing',\$,"
        '($element),$pset',
  );
}

/// Slab thickness of the fitted vector objects' solids, in metres — thin on
/// purpose: the object is a SURFACE with an outline, and the solid exists so
/// BIM tools show it at all. Unvalidated until device-tested.
const double _vectorSlab = 0.02;

/// The IfcFacetedBrep solid prism for [boundary] (world-space xyz vertices,
/// CCW seen from the normal side) extruded [thickness] metres along unit
/// normal [n]: fan-triangulated caps plus one quad per boundary edge, in
/// exactly the emission order the historical inline plane code used, so the
/// flag-OFF output stays byte-identical. Returns the `#id` of the brep.
String _slabBrep(
  _StepWriter w,
  List<List<double>> boundary,
  List<double> n,
  double thickness,
) {
  final top = [
    for (final v in boundary)
      <double>[
        v[0] + thickness * n[0],
        v[1] + thickness * n[1],
        v[2] + thickness * n[2],
      ],
  ];

  String point(List<double> v) => w.add(
        'IFCCARTESIANPOINT',
        '(${_r(v[0])},${_r(v[1])},${_r(v[2])})',
      );
  final bIds = boundary.map(point).toList();
  final tIds = top.map(point).toList();
  String loop(List<String> ids) => w.add('IFCPOLYLOOP', '(${ids.join(',')})');

  // Closed shell: fan-triangulated caps (outward top / inward-normal bottom)
  // plus one outward quad per boundary edge. The outlines are CCW seen from
  // the normal side, so the windings below point every face outward.
  final loops = <List<String>>[];
  for (var k = 1; k < boundary.length - 1; k++) {
    loops.add([tIds[0], tIds[k], tIds[k + 1]]); // top cap fan, +normal
  }
  for (var k = 1; k < boundary.length - 1; k++) {
    loops.add([bIds[0], bIds[k + 1], bIds[k]]); // bottom cap fan, −normal
  }
  for (var k = 0; k < boundary.length; k++) {
    final k1 = (k + 1) % boundary.length;
    loops.add([bIds[k], bIds[k1], tIds[k1], tIds[k]]); // side quads
  }
  final faces = <String>[];
  for (final l in loops) {
    final bound = w.add('IFCFACEOUTERBOUND', '${loop(l)},.T.');
    faces.add(w.add('IFCFACE', '($bound)'));
  }
  final shell = w.add('IFCCLOSEDSHELL', '(${faces.join(',')})');
  return w.add('IFCFACETEDBREP', shell);
}

String _building(_StepWriter w, Scan scan, String placement) => w.add(
      'IFCBUILDING',
      "'${_guid(scan.id, 'building')}',\$,'Building',\$, \$,$placement,\$,\$,"
          '.ELEMENT.,\$, \$,\$',
    );

/// Unit length (x, y, z); an all-zero input maps to +Y (ARCore's up).
List<double> _normalized(double x, double y, double z) {
  final l = math.sqrt(x * x + y * y + z * z);
  return l > 0 ? <double>[x / l, y / l, z / l] : <double>[0, 1, 0];
}

/// The plane boundary as world-space xyz vertices: the captured outline when
/// the scan recorded one (§6.4, ≥3 vertices), else the extent rectangle built
/// on the plane around the centre — CCW seen from the normal side, matching
/// the DXF exporter's 3DFACE winding.
List<List<double>> _planeBoundary(ScanPlaneInfo p) {
  if (p.polygonVertices > 0 && p.polygon.length >= 9) {
    return [
      for (var i = 0; i + 2 < p.polygon.length; i += 3)
        <double>[p.polygon[i], p.polygon[i + 1], p.polygon[i + 2]],
    ];
  }
  final n = _normalized(p.nx, p.ny, p.nz);
  // Tangent ⊥ normal: (0,1,0) × n, falling back to (1,0,0) × n for
  // gravity-aligned (±Y) normals where the first cross collapses.
  var tx = n[2], ty = 0.0, tz = -n[0];
  if (tx * tx + ty * ty + tz * tz < 1e-12) {
    tx = 0.0;
    ty = -n[2];
    tz = n[1];
  }
  final tl = math.sqrt(tx * tx + ty * ty + tz * tz);
  tx /= tl;
  ty /= tl;
  tz /= tl;
  final bx = n[1] * tz - n[2] * ty; // b = n × t, so (t, b, n) is right-handed
  final by = n[2] * tx - n[0] * tz;
  final bz = n[0] * ty - n[1] * tx;
  final hx = p.extentX / 2, hz = p.extentZ / 2;
  List<double> corner(double sx, double sz) => <double>[
        p.cx + sx * hx * tx + sz * hz * bx,
        p.cy + sx * hx * ty + sz * hz * by,
        p.cz + sx * hx * tz + sz * hz * bz,
      ];
  return [corner(-1, -1), corner(1, -1), corner(1, 1), corner(-1, 1)];
}

/// Sequential STEP entity emitter — ids `#1..N` strictly in creation order.
class _StepWriter {
  final List<String> _lines = [];
  int _next = 1;

  /// Emits `#id=KEYWORD(args);` and returns the `#id` reference for callers.
  String add(String keyword, String args) {
    final id = _next++;
    _lines.add('#$id=$keyword($args);');
    return '#$id';
  }

  String body() => _lines.isEmpty ? '' : '${_lines.join('\n')}\n';
}

/// A valid 22-character IFC GlobalId (128 bits, `0-9A-Z_$` alphabet), derived
/// deterministically from the scan id + a role label via FNV-1a — never
/// [Random], so re-exports produce byte-identical files.
String _guid(String scanId, String role) {
  var v = BigInt.zero;
  for (final tag in const ['a', 'b', 'c', 'd']) {
    v = (v << 32) | BigInt.from(_fnv1a32('$scanId|$role|$tag'));
  }
  const alphabet =
      '0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz_\$';
  final out = StringBuffer();
  for (var i = 21; i >= 0; i--) {
    out.write(alphabet[((v >> (6 * i)) & BigInt.from(0x3F)).toInt()]);
  }
  return out.toString();
}

/// (degrees, minutes, seconds, microseconds) — IfcCompoundPlaneAngleMeasure;
/// the sign lives on the degrees component only, per the IFC definition.
String _compoundAngle(double degrees) {
  final sign = degrees < 0 ? '-' : '';
  final a = degrees.abs();
  var d = a.floor();
  final minF = (a - d) * 60;
  var m = minF.floor();
  final secF = (minF - m) * 60;
  var s = secF.floor();
  var micro = ((secF - s) * 1e6).round();
  if (micro > 999999) {
    micro = 0;
    s += 1;
  }
  if (s > 59) {
    s = 0;
    m += 1;
  }
  if (m > 59) {
    m = 0;
    d += 1;
  }
  return '($sign$d,$m,$s,$micro)';
}

/// STEP REAL with enough digits to round-trip metre coordinates far inside the
/// 1e-6 tolerance: plain decimal in the everyday range, exponential outside.
String _r(double v) {
  if (v == 0) return '0.';
  if (v.abs() >= 1e-4 && v.abs() < 1e7) {
    var s = v.toStringAsFixed(9);
    while (s.endsWith('0')) {
      s = s.substring(0, s.length - 1);
    }
    return s.endsWith('.') ? '${s}0' : s;
  }
  final e = v.toStringAsExponential(10);
  final i = e.indexOf('e');
  return '${e.substring(0, i)}E${e.substring(i + 1)}';
}

/// A STEP string: printable ASCII, `'` doubled, `\` doubled, everything else
/// (accents, control characters) as `\X2\<UTF-16 hex>\X0\` runs.
String _s(String s) {
  final out = StringBuffer();
  var hex = false;
  for (final cu in s.codeUnits) {
    final plain = cu >= 0x20 && cu <= 0x7E && cu != 0x27 && cu != 0x5C;
    if (plain) {
      if (hex) {
        out.write(r'\X0\');
        hex = false;
      }
      out.writeCharCode(cu);
    } else if (cu == 0x27 && !hex) {
      out.write("''");
    } else if (cu == 0x5C && !hex) {
      out.write(r'\\');
    } else {
      if (!hex) {
        out.write(r'\X2\');
        hex = true;
      }
      out.write(cu.toRadixString(16).toUpperCase().padLeft(4, '0'));
    }
  }
  if (hex) {
    out.write(r'\X0\');
  }
  return out.toString();
}

/// FNV-1a 32-bit — a stable hash (unlike [String.hashCode]) so IFC GUIDs never
/// change between runs or platforms.
int _fnv1a32(String s) {
  var h = 0x811C9DC5;
  for (var i = 0; i < s.length; i++) {
    final cu = s.codeUnitAt(i);
    h = _fnvMix(h, cu & 0xFF);
    h = _fnvMix(h, (cu >> 8) & 0xFF);
  }
  return h;
}

/// One FNV-1a round with explicit 32-bit arithmetic, so the result matches on
/// the VM and the web (no 64-bit wrap-around reliance).
int _fnvMix(int h, int byte) {
  h ^= byte & 0xFF;
  final lo = h & 0xFFFF, hi = h >> 16;
  return ((lo * 0x01000193) + ((hi * 0x01000193) << 16)) & 0xFFFFFFFF;
}
