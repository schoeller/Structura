# Structura — DECISIONS log

Per docs/VECTORIZE-BRIEF.md: every threshold is a named constant in one place
per module, doc-commented "unvalidated until device-tested", and logged here.
Decision points marked "agent default, pending owner" are to be reviewed with
the owner before any threshold that affects shipped output is finalised.

## Vectorize Phase 1 — plane objects (this session)

### D1 — cluster seeding: detected planes first, histogram fallback
**Agent default, pending owner.** `fitPlanes` seeds one cluster per recorded
`ScanPlaneInfo` (normal + centre, input order) when the scan has detected
planes, and falls back to a dominant-normal histogram (24 azimuth × 12
elevation bins, ≥2% support) when it has none. Matches the brief's default;
the histogram path is what older scans and plane-less captures use.

### D2 — road is a user tag until the ML phase
**Agent default, pending owner (the brief fixes the direction; the exact UX
is ours).** Geometry never assigns `VectorClass.road` — roads lie at ground
level, so height cannot separate them from ground. The viewer's vector-object
list offers "Tag as road" for ground and unclassified planes and "Remove road
tag" for roads; the tag lives in the object's class (`primitives.json`) and
flows into the report and the DXF/IFC exports. Removing the tag re-classes
from geometry: |ny| ≥ `kRoadUntagHorizontalNy` (0.8 — unvalidated until
device-tested) → ground, else unclassified plane. The pre-tag class is not
stored (the sidecar schema stays the core's) — that is why removal re-derives
rather than restores. At fit time, a region grown from a road-tagged detected
plane is classed road via `fitPlanes`' `roadTagIds` hook (decimal
detected-plane indices).

### D4 — fitting and straightening share one set of fitted planes (owner)
**Decided by the owner** (brief, Phase 1 step 4). One set of fitted planes
drives both: the objects are fitted on the mesh as it is after the existing
processing steps, and "Straighten walls" snaps the mesh to THOSE planes when
the scan carries them (`regularizeRoom`'s `fittedObjects`), falling back to
the recorded detected planes exactly as before when it does not. Objects and
the straightened mesh therefore agree by construction. Which source drove a
straighten is recorded in `processMetricsJson` as `straightenedPlaneSource`
(`fitted` / `detected`) and in `StraightenMetrics.planeSource`. On the fitted
path the recorded planes stay untouched; on the detected path today's
behaviour is preserved byte-for-byte (existing tests pass unchanged).

### IFC mapping (verified against IFC4X3_ADD2 with IfcOpenShell 0.9.0)
- ground → `IfcSlab`, PredefinedType `.FLOOR.`
- wall → `IfcWall`, PredefinedType `.STANDARD.`
- sheet pile → `IfcPile`, PredefinedType `.USERDEFINED.`, ObjectType
  `'Sheet pile'`. IfcPileTypeEnum has NO sheet-pile value in IFC4 or IFC4x3
  (BORED, COHESION, DRIVEN, FRICTION, JETGROUTING, SUPPORT, USERDEFINED,
  NOTDEFINED); a `STEEL` keyword is rejected by the schema, so the documented
  choice is **USERDEFINED + ObjectType** (STEEL was the task's alternative
  and does not exist in the enumeration).
- road → `IfcRoad`, PredefinedType `.USERDEFINED.`, ObjectType `'Road'`.
  IfcRoad EXISTS in IFC4X3_ADD2 (an IfcFacility, not an IfcElement), and
  IFC4x3 widened `IfcRelContainedInSpatialStructure.RelatedElements` to
  `SET [1:?] OF IfcProduct`, so a geometric IfcRoad contained in the storey
  is schema-valid — no fallback to IfcSlab needed.
- unclassified plane → `IfcBuildingElementProxy`, PredefinedType
  `.USERDEFINED.`, ObjectType `'Structura unclassified plane'`.
- Geometry: each object is an `IfcFacetedBrep` slab of 0.02 m thickness
  (`_vectorSlab` — unvalidated until device-tested) built from its outline,
  reusing the exporter's slab builder (the planes' own 0.05 m breps are
  unchanged; flag-OFF output stays byte-identical).

### Thresholds — every value is unvalidated until device-tested

`PlaneFitOptions` (lib/vectorize/plane_objects.dart — the fitter's tuning):

| Constant | Value | Role |
|---|---|---|
| `defaultNormalDotThreshold` | 0.98 (≈11.5°) | region-growing normal similarity |
| `defaultDistanceBandVoxels` | 1.0 | distance band in voxels (≥ one voxel per brief) |
| `defaultDistanceBandMinMeters` | 0.02 m | band floor (a fixed 2 cm band is finer than Room's 3 cm voxels) |
| `defaultVoxelSizeMeters` | 0.03 m | voxel size when the scan reports none |
| `defaultMinRegionPoints` | 50 | minimum region size |
| `defaultGroundMaxTiltDeg` | 15° | ground candidate tilt window |
| `defaultWallMaxTiltDeg` | 15° | wall candidate tilt window |
| `defaultSheetPileMinAspectRatio` | 3.0 | sheet-pile elongation gate |
| `defaultSheetPileMinAreaM2` | 1.0 m² | sheet-pile minimum area |
| `defaultRippleMinAmplitudeMeters` | 0.01 m | ripple measurability floor |
| `defaultRippleMinPeriodMeters` | 0.05 m | ripple period search lower bound |
| `defaultRippleMaxPeriodMeters` | 1.0 m | ripple period report upper bound |
| `defaultHistogramBins` | 24 | histogram fallback seeding bins |

Internal fitter constants (lib/vectorize/plane_fit.dart, all "unvalidated
until device-tested"): histogram support fraction 0.02 and 24-triangle floor,
15° seed-merge separation, 16-seed cap, 16-vertex outline simplification,
ripple bin width = minPeriod/2, ripple correlation ≥ 0.5 (±0.02 fundamental
tolerance), Jacobi 32 sweeps / 1e-13, covariance trace 1e-12, hull epsilon
1e-12, seed-normal epsilon 1e-9.

Integration constants added by this session:

| Constant | Value | Where | Role |
|---|---|---|---|
| `_objectVerticalToleranceDeg` | 10° | lib/mesh/regularize.dart | converted fitted plane: VERTICAL vs horizontal split (mirrors `RegularizeOptions.verticalToleranceDeg`) |
| `kRoadUntagHorizontalNy` | 0.8 | lib/vectorize/persistence.dart | "near-horizontal" for road-tag removal (D2) |
| `_vectorSlab` | 0.02 m | lib/export/ifc_exporter.dart | vector object brep thickness |
| straighten metrics keys | `straightenedPlaneSource` | lib/mesh/straighten.dart | audit of which plane source drove a straighten |

### Related notes
- The `vectorizePlanes` flag defaults to OFF everywhere; flag-OFF output
  (processing bytes, DXF, IFC) is pinned by
  `test/vectorize_flagoff_golden_test.dart`. The capture screen does not yet
  expose a toggle — activation awaits a settings switch (and device
  validation) in a later session; tests drive the flag directly.
- The sidecar `formatVersion` is 1; unknown/newer versions load as "no
  objects", never throw. Unknown enum names degrade to the neutral member
  (the core object model's own contract).
- One file outside this phase's declared edit list was touched:
  `lib/export/export_service.dart` — the DXF case now calls
  `MeshExporters.encodeDxfForScan(scan)` (one line) and the DXF/IFC
  availability check accepts a scan with vector objects but no recorded
  planes. Without it the app's export sheet could never reach the vector DXF
  encoder; the flag-OFF bytes are unchanged.

## Vectorize Phase 2 — live fit during the scan (this session)

### D5 — the "is more scanning needed?" verdict thresholds
**Agent default, pending owner.** The Phase 2 coverage verdict
(lib/vectorize/coverage_verdict.dart) judges a ROOM scan from the live
provisional objects plus the progress events' observed-direction sectors.
All constants below are **unvalidated until device-tested**:

| Constant | Value | Role |
|---|---|---|
| `kVerdictMinExtentCaptured` | 0.6 | a wall counts as CAPTURED only above this `extentCovered` |
| `kVerdictMinConfidence` | 0.4 | … and only above this `confidence` |
| `kVerdictMinWallsForRoom` | 3 | captured walls needed for "enough" |
| `kVerdictMinSectorCoverage` | 0.3 | every 45° direction sector must reach this for "enough"; below it the sector is named as empty |
| `kVerdictCeilingMinVerticalNy` | 0.9 | \|ny\| for a ceiling candidate (an unclassified plane with a near-vertical normal is by construction above the mesh mid-height) |
| `kVerdictSectorCount` | 8 | the sector count the events carry; any other length = "sectors unavailable" → the sector rule is skipped AND the "enough" reason says so |

Verdict priority (first fired rule wins): no floor yet → no wall captured →
a partly captured wall (the closest-to-done one, named by its side relative
to `cameraYawDeg`: ahead / left / right / behind) → an empty direction
sector (all-zero sectors read as "too early to steer" and are skipped) →
missing ceiling → wall-count shortfall ("Keep scanning: N of 3 walls
captured so far") → enough. Never a percentage, never the word "accuracy".
The live fit's per-preset voxel sizes (Room 0.03 m, Object 0.005 m, Outdoor
0.05 m — the numbers the setup sheet already states) and the warm-start
constants (`liveFitSeedMaxAngleDeg` 15°, `liveFitSeedMaxOffsetMeters` 0.30 m,
`liveFitMaxLiveSeeds` 8) live in lib/vectorize/live_fit.dart, same
unvalidated status. The snapshot drop policy is: at most ONE fit pending —
a snapshot arriving during a fit replaces the pending one and runs when the
current fit lands (drop, never queue); snapshots whose `liveSeq` is not
greater than the last accepted one are stale and dropped.

### Android-first (iOS deferred)
The `liveVectorize` flag (default OFF) is offered ONLY for Room scans on
Android (the same rule as the flatter-walls switch): iOS has no live point
stream yet, so live fitting is deferred there — post-capture Phase 1 fitting
works on both platforms unchanged. Events without the `live*` keys (iOS,
flag OFF, older Android builds) change nothing: no fits, no verdict, no
report row, byte-identical behaviour. At finish the live objects are
discarded and the post-capture fit stays authoritative; the scan records
only its FIRST "enough" moment (`liveFitEnoughSeconds` in
processMetricsJson, with `liveVectorize: true`) so the report can state how
long the scan took to reach it — or that it never did.

## Vectorize Phase 3 — live overlay drawing + drift handling (this session)

### D3 — which live drift variant shipped: detect + disclose live, correct at finish
**Agent default, pending owner.** The brief (Phase 3 step 4b) allowed either
applying the density-normalized duplication check to a live window, or
detect + disclose with correction only at finish. The DETECT + DISCLOSE
variant shipped: the duplication check does NOT run live in this phase. On a
loop closure whose measured seam offset exceeds
`kLiveOverlayLoopSeamDriftMeters` (0.10 m), ALL live objects are marked
stale (dimmed), the next snapshot re-fits them WITHOUT the warm start (one
bounded re-fit), and ONE guidance line names the measured seam. The
correction itself stays where it is proven: at finish, through the existing
DeDrift analysis/merge path and the report's loop row. Small closures (≤ the
threshold) ride the existing Details/report rows alone.

### Staleness rules (drift handling 4a) and overlay send policy
All constants in lib/vectorize/live_overlay.dart — **unvalidated until
device-tested**:

| Constant | Value | Role |
|---|---|---|
| `kLiveOverlayStaleAlphaFactor` | 0.35 | extra factor while an object is stale (tracking lost or seam re-fit pending) — dimmed, never hidden |
| *(removed)* `kLiveOverlayAlphaFactor` | — | removed: drawn alpha = the raw fit confidence; the ONE global dimmer is the native `LiveOverlayCodec.OVERLAY_ALPHA` (0.45, FusionCore.kt), applied once at draw time so factors cannot compound |
| `kLiveOverlayUpdatedRelativeChange` | 0.25 | an object whose inlierCount changed between consecutive fits by MORE than this fraction is labelled "updated" in Details (region moved). Kept, not dropped, NOT dimmed |
| `kLiveOverlayLoopSeamDriftMeters` | 0.10 m | seam offsets above this mark everything stale + one clean re-fit + the guidance line; at or below, disclosure only |
| `kLiveOverlayMinOutlineVertices` | 3 | a drawable object needs a closed (≥ triangle) outline |

- Tracking lost: the typed capture state `trackingLost` (or ARKit's
  `limitedTracking`) marks ALL live objects stale; Details says
  "provisional — tracking lost, refitting". When tracking RETURNS, the next
  snapshot re-fits WITHOUT the warm start (the stale objects must not seed
  the fit that replaces them); staleness clears only once that fresh fit
  lands.
- Overlay sends: at most ONE per live fit, plus one per staleness
  TRANSITION (tracking lost / seam closed — so a dim-factor change actually
  reaches the renderer). Cleared (empty payload) on finish, cancel, pause,
  error, and dispose.
- The payload (lib/vectorize/live_overlay.dart, pure Dart) carries, per
  object in fit order: the closed outline in the scan world frame
  (Float32List XYZ), the outline vertex count, the class code (0 ground,
  1 road, 2 wall, 3 sheetPile, 4 unclassifiedPlane), and the alpha.
  Non-provisional objects, outlines under three vertices and non-finite
  coordinates are skipped — never a crash. Empty points CLEAR the native
  overlay; mismatched lengths answer PlatformException('invalid-overlay'),
  which the Dart side logs once and swallows (as is MissingPluginException —
  iOS and older Android builds simply draw no overlay; the HUD is unaffected,
  and the overlay is Android-only this phase per the owner's deferral).

### Finish (drift handling 4c)
When live fitting was on for the scan, the capture screen runs the
post-capture plane fit (`ScanProcessor.process` with `vectorizePlanes:
true`), so the final objects persisted beside the scan are authoritative;
the live (provisional) objects are discarded. The report discloses the
handover with one fixed Accuracy row —
"Objects shown live during capture were provisional — the vector rows above
are the final re-fit." (`CaptureReport.liveProvisionalSummary`, shown by the
Report tab AND the PDF, `liveFitActive`-gated like the Live fit row).

## Corridor fixes — measured on a real recording (this session)

Evidence: one real scan of a 20 × 3 × 2.5 m corridor (white walls and ceiling,
dark floor; ARCore depth from motion on a Pixel 7a; 418 frames, 69 s). The
recording was replayed offline with different settings and the fitter was run
on each result. This is one recording: every value below is validated on it
and unvalidated beyond it.

### D6 — Room confidence cutoff: 128 → 64
- With the cutoff at 128 the scan discarded 69% of all depth points for low
  confidence; most of the discarded depth was on the plain white walls.
- Replaying with cutoff 64 doubled the wall surface in the mesh (6 → 15 m²)
  with a modest increase in roughness (typical wall patch 29 → 35 mm thick).
- Object and Outdoor presets keep 128 (close-range noise matters for Object;
  no outdoor recording has been measured).

### D7 — Soft confidence weighting: NOT adopted as a default
- A new `ConfidenceMode.SOFT` counts each depth point in proportion to its
  confidence instead of discarding it below the cutoff. It is available for
  replay experiments and for future presets.
- On the corridor recording it kept seven times more points, but the walls
  came out rougher (typical patch 40 mm thick, only 47% of patches under
  4 cm) and the plane fitter could assign almost none of the extra points
  (about 95% unassigned). The exponent, floor and weight cap made no
  measurable difference.

### D8 — Plane fitter: distance band of two voxels; residual seeding; merging
- With a one-voxel band most wall points of the corridor stayed unassigned.
  With two voxels the largest wall gained 7,542 points and the floor 5,982
  (against 3,445 and 3,340 at the previous settings).
- The fitter always searches the points not claimed by a found plane (up to
  four rounds), because ARCore reported no planes at all in this scan and the
  previous logic only searched on its own when no planes had been detected.
- Neighbouring planes that lie in one surface are merged, so a floor that the
  phone reports as several pieces becomes one object.
- Objects made of noise are not shown; a weak sheet-pile candidate is
  classed as a wall.

### Thresholds changed in this session (all unvalidated beyond the one recording)
- `PlaneFitOptions.defaultDistanceBandVoxels`: 1.0 → 2.0
- `PlaneFitOptions.defaultRippleMinAmplitudeMeters`: 0.01 → 0.015
- `PlaneFitOptions.defaultRippleMinPeriodMeters`: 0.05 → 0.10 (real sheet-pile
  corrugation is coarser than the spacing of scan points)
- Ripple sampling guard: a ripple is only searched when at least 80% of the
  bins hold points and every populated bin holds at least 3 points
- Room preset `minConfidence`: 128 → 64


### D9 — Live fit no longer waits for detected planes
- While scanning, the live fit returned nothing as long as ARCore had
  detected no planes and no earlier objects existed (the start of every scan
  in a scene without detectable planes, such as this corridor).
- It now searches the snapshot on its own from the first second, using the
  same fallback as the fit after the scan.
- On the real corridor points (4,795-point slice) the live fit now finds the
  floor and the 11 m wall (499 and 463 points) in under 50 ms on a desktop;
  the opposite wall and the ceiling are not in the data and cannot be found.

## Scan quality batch — measured on three real recordings (this session)

Evidence: three real scans made with a Pixel 7a (depth from motion): a 20 m
corridor, a 6.5 × 7.5 m room, and a 3 × 3.1 × 5.4 m room scanned with the
phone pointed at the ceiling. Each was replayed offline and the fitter was run
on the resulting meshes. Every value below is validated on these recordings
and unvalidated beyond them.

### D10 — Recording no longer syncs to storage on every frame
- The frame recording called the storage sync once per frame, which took about
  1.5 s per frame and left the scan engine roughly a minute behind the camera
  over a 60 s scan.
- It now syncs every 5 s and always when the recording closes. If the app is
  killed during a recording, up to the last five seconds of frames may be
  lost; a closed recording is complete.
- The recorded bytes are unchanged. The saving has to be confirmed on a phone.

### D11 — Tracked feature points
- The phone's tracked points are collected with outlier filtering, in the same
  way as the reference approach: a point counts after five frames, samples far
  from the cluster are discarded, the representative position is the mean.
- They anchor the plane fit with a wider band and double weight, but cannot
  form an object on their own. They are also used by the aim-to-fit preview.

### D12 — Ceiling class and height-band classing
- There is now a ceiling class. A ceiling is exported as a roof slab in IFC.
- The ceiling of the third scan is bent by 26° to 36° in places by tracking
  drift. Classing therefore uses the room's height range as well as tilt: a
  surface in the top 30% of the height and within 45° of horizontal is a
  ceiling; in the bottom 25% and within 30°, a floor; in between and within
  40° of vertical, a wall. Steeper surfaces and flat surfaces in the middle of
  the room stay unclassified.
- A plane in the middle of the room tilted 30° from vertical is therefore now
  a wall (it was unclassified before).

### D13 — Merging and its cap
- Overlapping pieces of one thick surface merge into one object that reports
  its thickness. Pieces of one ceiling that are tilted differently merge too.
- A chain of merges is capped at 0.50 m of total thickness: without the cap, a
  corridor scan produced an 84 cm thick "wall".

### D14 — Aim-to-fit preview and stabilising phase
- While scanning, a plane is fitted to the points near the centre of the
  screen on every update and drawn immediately, with a line naming it.
- Capture starts after tracking has been stable for 1.5 s. The elapsed timer
  starts after that window.

### D15 — Graphics processor
- The 3D view hands all triangles to the graphics processor in one call.
  Drawing took 68 ms per frame for 60,000 triangles before and 14 ms after, in
  the test environment on a desktop. Full surfaces are shown up to 400,000
  triangles (the limit was 60,000).
- While scanning, the scanned surface is drawn as points fixed in the room
  across the whole camera view, on by default and remembered in the settings.
- Scan-engine maths was not moved to the graphics processor: frame fitting
  takes under 2 ms of a 33 ms budget, so the measurements do not justify it.

### Results of the fitter on the three recordings
- Corridor: one long wall with 7,542 points, the floor with 5,982.
- Room: one ceiling, one floor, seven wall pieces.
- Ceiling scan: three ceilings (the largest with 1,142 points), five walls.
