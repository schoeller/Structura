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
| `defaultDistanceBandVoxels` | 2.0 | distance band in voxels (1.0 at Phase 1; changed to 2.0 in D8 below) |
| `defaultDistanceBandMinMeters` | 0.02 m | band floor (a fixed 2 cm band is finer than Room's 3 cm voxels) |
| `defaultVoxelSizeMeters` | 0.03 m | voxel size when the scan reports none |
| `defaultMinRegionPoints` | 50 | minimum region size |
| `defaultGroundMaxTiltDeg` | 25° | ground candidate tilt window (15° at Phase 1; raised to 25° with the ceiling class, D12) |
| `defaultCeilingMaxTiltDeg` | 25° | ceiling candidate tilt window (added with the ceiling class, D12) |
| `defaultWallMaxTiltDeg` | 15° | wall candidate tilt window |
| `defaultSheetPileMinAspectRatio` | 3.0 | sheet-pile elongation gate |
| `defaultSheetPileMinAreaM2` | 1.0 m² | sheet-pile minimum area |
| `defaultRippleMinAmplitudeMeters` | 0.015 m | ripple measurability floor (0.01 m at Phase 1; changed in D8) |
| `defaultRippleMinPeriodMeters` | 0.10 m | ripple period search lower bound (0.05 m at Phase 1; changed in D8) |
| `defaultRippleMaxPeriodMeters` | 1.0 m | ripple period report upper bound |
| `defaultHistogramBins` | 24 | histogram fallback seeding bins |

Internal fitter constants (lib/vectorize/plane_fit.dart, all "unvalidated
until device-tested"): histogram support fraction 0.02 and 24-triangle floor,
15° seed-merge separation (`_histogramMinSeparationRad` 0.26 rad), 16-seed
cap, 16-vertex outline simplification, ripple bin width = minPeriod/2, ripple
correlation ≥ 0.7 (`_rippleMinCorrelation`; a flat wall with 1 cm of noise
still cleared the previous 0.5 once the band was widened to two voxels),
fundamental-tolerance 0.02 on the correlation, Jacobi 32 sweeps / 1e-13,
covariance trace 1e-12, hull epsilon 1e-12, seed-normal epsilon 1e-9.

The table shows the values the code has on 2026-12-05, not the Phase 1
values. Where the two differ, the table says so and the change is recorded
under the batch that made it (D8, D12).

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

### Both platforms since v0.14.0 (Android first, iPhone added later)
The `liveVectorize` flag (default OFF) was offered only for Room scans on
Android at first (the same rule as the flatter-walls switch), because the
iPhone plugin had no live point stream. Since v0.14.0 the iPhone plugin sends
the same `live*` keys (`ios/Runner/StructuraCapturePlugin.swift` reads the
`liveVectorize` start argument and emits `liveSeq`, `livePointCount`,
`livePoints`, `livePlaneCount`, `livePlanes` from the tracked feature points),
so live fitting, the verdict, the overlays and the surface preview exist on
both platforms. The iPhone side is compiled by CI but has never been run on a
device; only Android is device-validated. Events without the `live*` keys
(flag OFF, older builds) change nothing: no fits, no verdict, no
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
  1 road, 2 wall, 3 sheetPile, 4 unclassifiedPlane, 5 ceiling), and the alpha.
  Non-provisional objects, outlines under three vertices and non-finite
  coordinates are skipped — never a crash. Empty points CLEAR the native
  overlay; mismatched lengths answer PlatformException('invalid-overlay'),
  which the Dart side logs once and swallows (as is MissingPluginException —
  older Android builds simply draw no overlay; the HUD is unaffected). The
  same payload is drawn by the Android renderer and, since v0.14.0, by the
  iPhone plugin (compiled, not run on a device).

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

## Review fixes — 2026-12-05

Decisions taken while fixing the findings of the 2026-12-05 review (branch
`review-fixes-2026-12`). None of these has been run on a phone.

### R1 — Resume probe separated from an explicit unpause (`unpause` argument)
`resume()` on the capture channel is a pure probe by default: it answers
whether a live checkpoint session exists and changes nothing; only
`resume(unpause: true)` asks a session the user paused to continue. Reason:
the screen needs to know whether "Continue scanning" is possible without
restarting a paused session as a side effect, so the question and the action
are two separate jobs behind one method.

### R2 — Back-gesture guard on the capture screen
The system back gesture on the capture screen asks before it leaves, in the
same cases as the Close button: a scan in progress and an unsaved result
waiting for a decision. Reason: an edge swipe used to leave the screen and
silently drop the scan or leave the camera session running.

### R3 — Scan metadata is written atomically
`scan.json` is written to a temporary file and renamed over the old one.
Reason: a rename is atomic on the file systems in question, so a crash or
kill in the middle of a save leaves either the complete old file or the
complete new one, never a truncated file the home screen cannot read.

### R4 — Typed errors for non-finite coordinates in LAS and GLB
The LAS and GLB writers throw a typed error when a coordinate is not a
finite number, instead of writing it. Reason: a NaN or infinity written into
a binary file is accepted silently and corrupts the reader's view of the
scan, so failing with a named error is the honest outcome.

### R5 — PDF: escape characters the bundled font cannot draw
Scan names in the PDF report have characters the bundled font cannot draw
replaced before the page is laid out. Reason: an unsupported glyph would
otherwise break the PDF text or render as nothing, and the report should
never fail over a scan name.

### R6 — Per-export location choice for E57 and IFC
Exporting an E57 or IFC file of a geotagged scan asks whether to include the
position, default off, exactly like the PDF report and the review bundle.
Reason: these files embed the GPS position in their headers, so the choice
belongs to the person exporting, each time, rather than to a global setting.

### R7 — Confirmation before sharing a frame recording
Sharing a recording from Diagnostics asks for confirmation first. Reason: a
recording contains the camera images of the scan, which is more than the
mesh a user may expect to be handing over.

### R8 — Mesh index width on iPhone follows ARKit's index size
When the iPhone plugin packs the mesh, it reads each triangle index with the
width ARKit reports (`bytesPerIndex`) instead of assuming 32-bit. Reason:
ARKit may hand over a 16-bit index buffer, and reading it as 32-bit would
turn the scan's triangles into nonsense without any error.

### R9 — The finish watchdog closes the session
When the finish watchdog fires, the session is closed, not just reported as
timed out. Reason: a finish that hangs must not keep the camera and the AR
session running after the user has been told the scan failed.

### R10 — Replay uses the live frame-time quantization
Replay quantizes frame times exactly as the live capture does. Reason: the
promise of a replay is that it repeats the live computation on the recorded
input, and a different time quantization would make the replay disagree with
the live result for reasons that have nothing to do with the data.

### R11 — Ceiling is class code 5 with its own native colour
The live overlay payload carries the ceiling as class code 5, and the native
renderer draws it in its own colour rather than the ground colour. Reason:
the ceiling has been its own class since D12, and an overlay that paints a
ceiling as a floor misleads the person scanning.

### Documents corrected in the same pass
The Phase 1 threshold table above now shows the values the code has (ground
and ceiling tilt 25°, ripple correlation 0.7, the D8 values) and the overlay
payload lists class code 5. Statements that the iPhone cannot be built, or
that live fitting and overlays are Android-only, were corrected in
`README.md`, `ROADMAP.md`, `docs/HANDOVER.md` and `docs/ARCHITECTURE.md`.

### R12 — Scanned points are hidden behind nearer objects (switch, default off)
The camera-view surface preview can fade a scanned point where the phone's
live depth shows that the real surface at that screen position is clearly
nearer (a chair or a person in front of an already-scanned wall). It is a
second switch under "Show scanned surface in camera view", it is remembered,
it exists on Android only, and it is OFF by default. Reason: the points used
to be drawn over everything in front of them, but the feature has never run
on a phone, so nobody may be switched into it by default.

How it decides:

- The live depth of a recent frame is kept as one small texture and read at
  each point's screen position, with no filtering (nearest neighbour). The
  frame order means the pass reads the copy an earlier frame made, so the
  depth is one or two frames behind the camera image.
- A point is fully visible while the live depth is within 8 cm of the
  point's distance or farther; it is fully hidden once the live depth is
  at least 16 cm or 2 % of the point's distance (whichever is larger)
  nearer; in between it fades linearly.
- Fail open: a point stays fully visible wherever the live depth is missing
  (no depth value), where its confidence is below 64 (on ARCore's 0–255
  scale), where no confidence image exists for that frame, or where the
  depth copy is older than 200 ms. A wrongly hidden point would read as "not
  scanned yet".
- With the switch off, the renderer does none of this and the frame is the
  one drawn before the feature existed.
- The occlusion shader is a separate program, built the first time it is
  needed. The plain preview keeps the shader it had before, and if the
  occlusion shader fails to compile on a phone the preview falls back to
  it.

The two tolerances, the confidence floor and the age limit are starting
values. None of them has been measured on a device.

### R13 — Fitted planes carry a standing: firm or doubtful
On a real iPhone 15 Pro scan ("Room_2", 67,884 mesh points) the fitter
reported 21 objects — 15 walls, 1 ceiling, 3 ground, 2 unclassified — but
only 7 planes were substantial. Eight "walls" carried 135–452 inlier points
at confidence 0.02–0.18, the ceiling 162 points at 0.03, and one "ground" of
196 points lay 0.97 m above the real floor at confidence 0.05. The bare
per-class counts overstated what was measured.

Fix: every fitted plane object derives a `standing` at display time from
facts it already carries — `firm` with at least 1000 inlier points AND
confidence at least 0.25, `doubtful` otherwise. The report summary counts
the split per class ("15 walls (6 firm, 9 doubtful)"), and each doubtful
object's report row and viewer-list entry says "doubtful —" plus the
dominating reason ("only 162 points"). Nothing is hidden or deleted:
doubtful objects stay on the map, in the report and in every export.
Provisional (live) objects get no standing — they are labelled provisional,
not graded.

- The thresholds are STARTING VALUES from that one scan; to be confirmed on
  more scans. On it, the rule doubts none of the 7 substantial planes
  (≥1,594 points, confidence ≥0.38) and passes none of the weak tail
  (≤962 points, confidence ≤0.18).
- Missing or unparsable numbers read as 0 (the tolerant parser's contract),
  so a damaged object degrades to doubtful — doubt is the honest default,
  never invented confidence.
- The standing is derived at display time: never persisted, and never fed
  back into the fitter, the classes, `primitives.json` or the
  DXF/IFC/LAS/PLY exports. The vectorize-OFF capture path is unchanged.

### R14 — The splat seed is offered as a labelled export row (2026-12-12)

The viewer's export sheet offers the captured cloud as one extra row,
"Gaussian splat seed (untrained)": the captured point set written in the
3DGS PLY layout by the existing `encodeSeedPly`, shared as a local file
`<scan>-splat-seed.ply` through the same system share sheet as the other
formats — no network, no photo library, no location ask (the seed carries
no GPS). The row is enabled only when the scan has a captured cloud (the
same gate as LAS) and greys out otherwise; its sub-text states plainly
that the file is not a trained splat and needs training on a computer.
The PLY header already says "untrained" and is unchanged, as are all
other exports. The capture screen's separate unsaved-scan sheet is
untouched.

### R15 — Planar completion is a viewer-only overlay (owner decision)
**Decided by the owner.** The viewer can draw a translucent, outlined surface
over each fitted plane object's outline ("Planar completion (inferred)", a
viewer switch, default OFF) so scan gaps are visible. It is INFERRED geometry
and labelled as such on screen ("…not scanned geometry; inner corners are cut
off" — outlines are convex hulls). It is paint-only: never saved into the
scan's mesh, never persisted, and absent from every export and from
`primitives.json` (verified byte-identical with the switch on and off). There
is no viewer-switch preference to persist it to, so the state lives in the
viewer's memory for the session and resets when the viewer reopens.

### R16 — The capture screen hides the camera image by default (owner decision)
**Decided by the owner.** The Android capture view no longer draws the live
camera image by default; it clears to ONE neutral dark grey (RGB `0x1C1C1E`,
the same single value on both platforms — `ArDepthRenderer.HIDDEN_CAMERA_COLOR_RGB`).
The Details panel gains a remembered "Show camera image" switch (default OFF,
persisted in `settings.json` as `cameraImage`): the channel method
`setShowCamera {'enabled': bool}` re-arms at HIDDEN on every start and is
re-applied right after it, like `setLiveSurfacePreview`/`setPointOcclusion`;
failures are swallowed (an iOS build without the method is unaffected).
Tracking, depth collection, pose updates and the watched world points are
untouched — only the image pass is skipped — and the measured surface points
still draw with their real colours on top of the neutral grey (the preview and
its occlusion UV update keep running). While the camera is hidden and nothing
has been measured yet, one calm hint ("Point the phone at a surface and move
slowly") sits over the grey. Switching the camera on returns the old look
exactly. The Details panel now scrolls instead of overflowing when its rows
exceed the viewport (three switches, large text scale).

### R17 — Mesh thinning sizes its grid off the surface, not the bounding box
Vertex-clustering decimation used to pick its cell size from the mesh's
bounding VOLUME (`maxDim / cbrt(targetVerts)`), which treats a room — a thin
shell, not a filled volume — as solid: a real 9 m corridor scan over the
triangle budget lost 98% of its points (a ~19 cm cell erased the surface). The
cell is now first estimated from the SURFACE (`sqrt(surfaceArea /
targetVerts)`, ~one vertex per cell, degenerate-area meshes fall back to the
old rule), then a short deterministic search — halve/double to bracket the
triangle target, bisect, and a Newton-style polish (`T ≈ C/cell²`) — walks the
cell size until the result is just under the budget, never over it, and within
~1% when the outcome allows. The clustering math, weld, island removal and all
budgets are unchanged. On the real replay mesh this keeps 105,755 of 128,533
points at 199,129 of 200,000 triangles where the old rule kept 3,988 points at
8,628 triangles.

## External review of 2026-12-13 — owner decisions

The owner accepted the ranked catalogue (I01–I11) of the external review of
2026-12-13 as the plan. The decisions taken with it:

### R18 — The external review of 2026-12-13 is accepted as the plan
**Decided by the owner.** The review's catalogue stands in for the roadmap:
measure and fix the gaps first (phone qualification, benchmark, accuracy
assurance, coverage, colour, cloud provenance, planes, formats, large-scan
envelope, review workflow), visualisation research last.

### R19 — Capture screen: real colour by default, coverage view explicit
**Decided by the owner.** The capture screen keeps the real room colour by
default. The coverage view (grey → yellow → green) is an explicit, separately
switchable view. Green means observation coverage, never accuracy.

### R20 — CAD/BIM export defaults to firm planes
**Decided by the owner.** DXF/IFC export includes firm planes by default.
Doubtful planes are exported only on explicit request and on a separate
layer/property, so a weakly supported surface never passes silently as a
measured one.

### R21 — ARKit stays the iPhone geometry source
**Decided by the owner.** The ARKit mesh remains the iPhone geometry until
measured evidence justifies an iPhone depth-fusion path; the desktop Kotlin
replay stays the experiment bench.

### R22 — Dot3D/ARKit comparisons are relative comparisons
**Decided by the owner.** A Dot3D or ARKit comparison is a relative
comparison. Real accuracy is claimed only against independent room
measurements.

### R23 — The catalogue order is the Next order
**Decided by the owner.** `ROADMAP.md`'s Next list follows the catalogue
order I01 → I11; USDZ/AR, photo/TrueDepth, web sharing and trained splats
follow after them.

### R24 — An iPhone recording is closed before its first scan save
An iOS checkpoint with an open recorder uses the existing native-not-implemented
→ `finish` fallback. The saved scan therefore receives the closed recorder's
counters and final `frames.str1`, linked through the plugin path or the unique
`recordDir` supplied at start. Only that final filename is accepted; a missing
file rejects the save rather than linking `.partial`. Recording-off iOS
checkpoints and all Android checkpoint/Continue behaviour stay unchanged. A
checkpoint finalized later by Done also replaces its saved diagnostics with the
closing finish's diagnostics. No numeric threshold was added.

### R25 — Plane fitting repairs for I07: duplicate-wall merge, one level per surface, bent-ceiling merge, rectilinear wall outlines
**Decided 2026-12-13, implementing review item I07** (measured against
private iPhone scans; see the eval tables in the session record):

- **Duplicate walls merge only when the union stays honest.** Two
  near-vertical patches whose planes are ≤ `duplicateMaxAngleDeg` (12°)
  apart and ≤ `duplicateMaxGapMeters` (0.30 m) apart at the seam unite
  into one wall — walls only; for horizontal surfaces a 0.3 m offset is a
  real level, not a twin. The binding gate is the UNION's re-projected
  spread ≤ `maxMergedThicknessMeters` (0.50 m), measured after the refit
  (`_uniteRegions`' `maxSpreadMeters`), with a cheap centroid-offset
  pre-filter first. Reason: two ~12°-apart corridor wall patches pass the
  centroid gate yet sit 0.64 m apart at the union's centre — merging them
  produced a 178 mm-RMS "wall"; a wrong merge is worse than two honest
  pieces. The gate now applies to EVERY union, coplanar ones included.
- **One level per surface.** Horizontal patches are grouped by
  `surfaceLevelStepMeters` (0.5 m): levels within half a step of a bigger
  level merge into it; a level a full step beyond the nearest bigger one
  is a phantom (Room_2's 1.0 m ghost floor) and is demoted to
  `unclassifiedPlane`, counted in the new
  `PlaneFitResult.inconsistentSurfaces`. Scoped to the FINAL pass only
  (`sourcePass == FitSource.finalPass`): a live fit is provisional and
  its warm-start architecture counts on a newly seen parallel plane
  surviving as its own object — the live_fit warm-start regression
  ("a second parallel floor is a second plane") pinned this. Deviation
  from the task's
  literal "keep the lowest/highest": the BEST-MEASURED member of the
  closest cluster keeps the class (most inliers; ties → lowest ground /
  highest ceiling) — Room_2's literal lowest ground is an 866-point
  phantom at y=−2.04, and literal-keeping would demote the real
  6,494-point floor at y=−1.49. A step ≤ 0.5 m beside the floor stays
  its own ground (furniture grade).
- **A small patch on the floor is not a level** (added 2026-12-13,
  v0.15.11). The step above cannot see a same-level duplicate: the real
  Corridor_2c scan (v0.15.10, iPhone 15 Pro) kept a 200-point patch as a second
  "ground" — 1.7% of the 11,863-point floor, 1.9° off it, its centroid 0.09 m
  from the floor's plane, its rectangle over the floor's. A same-class surface
  that (1) has at most `surfacePatchMaxInlierShare` (5%) of the keeper's
  inliers, (2) lies under one `surfaceLevelStepMeters` from the keeper's plane
  at its centroid, (3) is within `surfacePatchMaxAngleDeg` (25°) of the
  keeper's normal and (4) has at least `surfacePatchInsideFraction` (90%) of
  its points inside the keeper's outline rectangle (one voxel of edge
  tolerance) is now demoted to `unclassifiedPlane` and counted like the
  phantom levels. The four numbers are choices, not measurements suited to
  more than this scan. A level beside or at the edge of the floor (a step, a
  platform) keeps its class — it fails (4).
  Evidence and limits. Synthetic scene (`test/plane_fit_surface_rules_test.dart`):
  a 169-point patch 10° off the floor inside its footprint was a second ground
  and is now demoted; the same patch beside the floor, or 40° off, or a step
  above it, is unchanged. Limits: (a) a patch within 5° of the floor and over
  its footprint is united with the floor by the thick-surface merge first
  (up to 0.35 m; the floor then reports that thickness), so this rule never
  sees it — on synthetic scenes; why the real 1.9° patch stayed apart on the
  phone is not known. (b) The fix on the saved Corridor_2c mesh, fitted as
  the app does (seeds from the scan's detected planes), changes nothing: that
  fit returns 25 objects where the phone returned 26, and has the patch merged
  into the floor. Condition (4) on the phone's patch is an estimate (94% of
  the points in its band inside the floor's rectangle): the saved file does
  not list which points are its inliers. Not yet seen working on a phone.
- **The room's mid-height is read from the trimmed bounds** (added 2026-12-14).
  Exactly horizontal surfaces are split into ground and ceiling by the
  midpoint of the mesh's vertical bounds; that midpoint now comes from the
  bounds with 1% of the points trimmed at each end (`midHeightTrimFraction`).
  Reason: the Corridor_2C scan (v0.15.11) holds a stair volume reaching 4.34 m,
  which moved the raw midpoint to 1.47 m, above the real ceiling at 1.14-1.25
  m. Both ceiling surfaces (5,827 and 4,962 points) were taken for floors and
  demoted, and a 523-point patch above them was the only ceiling. With the
  trimmed midpoint (0.97 m) both are ceilings; every other object keeps its
  class and point count. The 1% share is a choice, checked on this scan and on
  one other recorded scan; a tall structure holding more of the points can
  still defeat it. Not run on a phone.
- **Bent ceilings merge through a second tier.** The strict tier (both
  pieces within the 25° ceiling tolerance of each other, upper half)
  is now qualified by the PAIR's relative angle; pieces beyond it but
  both in the top height band within `ceilingMaxBandTiltDeg` (45°) of
  horizontal — the drift-bent 26–36° fragments the old gate kept apart —
  merge via the band tier (fold-gap + outline contact), reporting the
  member planes' spread as thickness. Every union still respects the
  0.50 m spread cap.
- **Rectilinear wall outlines replace the hull only when clearly
  supported.** The inlier footprint is binned into
  `wallOutlineCellMeters` (0.12 m) cells; the largest 4-connected
  component (≥ 90% of filled cells) is traced as an axis-aligned
  polygon, collinear runs merged, one-cell jogs straightened. The trace
  replaces the hull only when it keeps ≥
  `wallOutlineMinNotchFraction` (8%) less area than the hull (a genuine
  notch), stays within the hull + 10%, ≤ 24 vertices, and ≤ 2% of
  points fall outside with a 1.5-cell grace; rectangles and ambiguous
  shapes keep the hull. Implementation note: the tracer's direction
  codes originally used a multiplier of 2 over a 3-valued axis — codes
  collided, every walk died unclosed and the feature silently fell back
  to the hull everywhere; found by instrumenting the gates, fixed to a
  multiplier of 3.

### R26 — Decimation searches the measured count; the cell floor never
binds the search
**Decided from evidence (v0.15.9 room-scan bug).** The v0.15.9 `decimate`
cell-size floor `maxDim/1000` (forced by a 10-bit-per-axis cluster key) turned
the whole cell search into a SINGLE sample whenever triangle-referenced far
geometry (≥30-triangle clusters survive the LiDAR island cull) inflated the
bounding box: the area-based first guess clamped up to the floor, that one
sample landed far under budget, and no phase could refine it — a 1.05M-triangle
13.8 × 13.3 × 4.0 m room collapsed to 10,493 triangles / 4,995 points (0.9% of
its points). Reproduced on desktop with a patch-soup shell of the same shape
(1.84 tris/vertex, ~3.3k components) plus four 32-triangle far-junk clusters:
0.14% of points kept; without the junk, the same code landed at 199,956 /
200,000. The rule now: the cluster key packs 21 bits per axis (grids up to
~2M cells per axis are exact), the floor is maxDim/2e6 and can no longer bind,
and the cell size is found by geometric bracket expansion plus a
geometric-mean bisection on the MEASURED triangle count — no assumed C/c² law,
no Newton polish. The returned mesh is always the most detailed UNDER-budget
result; dense shells (240k / 600k / 1.1M triangles) land within ~1% of the
budget deterministically.

### R27 — Scan colours are "as seen" by default; neutralisation is one opt-in estimate
**Decided by the owner.** The default keeps saved colours exactly as the
camera saw them — the faithful record of the room's light. There is no
neutral reference (grey card, known-white surface) in the capture data, so
any neutralisation is an ESTIMATE that assumes a typical surface in the room
is neutral; it must never masquerade as measured appearance.

Consequently: ONE default-off switch ("Neutralise colours (estimate)",
stored per app in the settings file; scans captured with it on record the
fact and the applied chroma offset in their own `processMetrics`), applied
at processing time to the saved mesh's vertex colours so every export
(OBJ, PLY, GLB, LAS/E57, review bundle, PDF) carries the same corrected
colours, with the uncorrected native colours archived in the raw capture
artifacts. The live scan view is NOT affected — it always shows the
camera's own colours (R19). When the switch is off, every output file is
byte-identical to before, and scans predating the feature read as "as
seen" (absent flag = off). Where the estimate WAS applied, the scan record,
the review bundle (scan.json, report.json, README), the Report tab and the
PDF state that the colours are neutralised by estimate, with the offset.

### R28 — PTS point-cloud export carries its provenance in a trailing comment block; LAS keeps its one spec fix; LAZ is not built
I08 (open-format interoperability). PTS (the Leica text family) joins the
export sheet (`lib/export/pts_exporter.dart`): count line, then
`x y z intensity [r g b]` in metres — intensity is the cloud's confidence
scaled to 0–255 when the cloud carries the buffer and **0** when it does not
(PTS family convention: Open3D's own writer emits 0.0; the comment block
states `intensity: none`), colour columns only when the cloud has colours
(readers detect the column layout from the first data line). The plan asked
for the provenance (unit, colour, origin) in "header comment lines"; it is
written as a `//` comment block AFTER the points instead, on reader
evidence: Open3D's PTS reader (verified against the installed 0.20.0)
rejects ANY line between the count and the points, while CloudCompare's
ASCII `.pts` filter skips `//` lines anywhere — a header block makes the
file unreadable in the one independent reader available here, and "other
programs read the files correctly" outweighs comment placement. Unknown
origin: no origin line, rest byte-identical. No geotag: PTS has no CRS slot.
One change to an existing format, wrong against the published spec:
`lib/export/las_exporter.dart` writes the geotagged file's OGC WKT CRS VLR
payload now as a NULL-TERMINATED string (LAS 1.4 R15 §3.2.2 "shall be a
null-terminated string"); untagged exports are byte-identical. The rest of
the LAS 1.4 output was audited against the spec by header offset and read
back with laspy 2.7.0 — no other deviation found (the GPS-time bit stays 0:
legal, the spec leaves the meaning to the bit and our time is 0.0 either
way). LAZ (compressed LAS) is NOT built and no `.laz` name is ever written:
LAZ is LASzip's chunked adaptive-arithmetic coding of separated point-record
dimensions with an indexed chunk table — a decoder-compatible encoder is a
large, numerically exact implementation needing verification against real
laszip/lazrs decoders, which this task does not have; it needs a Dart (or
FFI/platform-channel) LASzip codec plus those decoders in CI. Round-trips:
files were read back with laspy 2.7.0 and open3d 0.20.0 (independent
open-source readers installed from PyPI into the project venv) — both parse
the output correctly; no commercial reader (LAStools, CloudCompare, PDAL,
Cyclone) exists on this machine, and CloudCompare/Open3D acceptance above
rests on their published sources.

### R29 — Accuracy assurance is measurement only: control/check spans, seam from poses
Plan item I03. A scan's scale accuracy is stated ONLY against independent
tape measurements, never against its own mesh. Measured spans carry a role:
CONTROL spans fit one scale factor (least squares through the origin); CHECK
spans are withheld and only test the fit, reported as tape − fitted scan
(signed, in metres and percent) with the RMS of the differences. Fewer than
two withheld check spans → the report says the accuracy is NOT checked, it
never shows a number. Calibrating in the viewer records its span as control
(plus the existing calibration, unchanged); a separate "Check span…" action
records a withheld span with no geometry change. The loop seam for iPhone
poses is likewise measurement only: the gap between the closure position and
the loop's first stored pose, method stated ("first vs last stored camera
pose (iPhone poses)"). DATA SEAM, not built: no build stores per-frame poses
with an iPhone scan (the STR1 recording is writer-only, no iOS/Dart reader);
the Dart measurement, model field (`Scan.loopPoses`), persistence and report
line are built for the day the iPhone plugin writes a `poses` array into the
finish result. Nothing merges the loop, nothing corrects geometry. Because
no iPhone or Android scan stores poses today, the Report tab and the PDF
print no loop-seam line for any real scan at this time.
### R30 — Absolute coverage guidance measures cell evidence, never invents it
**Decided by the owner's plan (I04).** The capture screen gains an absolute
coverage line fed only by data native already delivers. Cell states come from
measured evidence: well-observed = re-observation in ≥ 2 delivered geometry
batches (a CHOICE — camera poses are not handed to Dart, so "two viewing
directions / two distances" is NOT computable); stale = tracking was lost at
or after the cell's last observation (DERIVED from the delivered typed
state), or the cell went unrefreshed for 90 frames (a CHOICE, ≈3 s at
~30 fps). Shares count the stored bounding volume, an honest lower bound.
The memory warning exists ONLY where the fused grid fill is delivered
(Android `voxelFill`/`voxelCapReached` at the HUD's 0.8 bar); with no
delivered value there is NO memory warning, never a guess. Scene-size warns
strictly past the preset's depth range mirrored from native settings
(room/outdoor 12 m, object 2.5 m). Shares travel under the report metrics'
named `coverage` key; old scans show no coverage rows. The live-fit verdict
is never changed — a contradiction with the shares is reported beside it.
Coverage colour stays an explicit alternative (R19 unchanged).
### R31 — Plane-fit improvements batch: pipes, normals, wide floors, outlier fence
**Branch `fix/trenchtwin-plane-fit`.** Four agreed improvements to
`fitPlanes`, all measured on ten synthetic trench scenes (harness
`zz_synth_test.dart`, never committed; numbers in
`/tmp/opencode/impl-trenchtwin/REPORT.md`).

1. **Pipe exclusion before seeding.** Curved-cell marking (27-cell position
   covariance λ2/λ3 ≤ `_pipeCurvedRatio` 6.0, corner filter) → 26-connected
   components → strided seed fits (axis = block-PCA ∨ block-normal
   eigenvector, centroid-init, then 3 growth passes anchored at the fit
   centre, clamp 0.12 m, growth may only improve) → normal-sweep coverage
   gate `_pipeMinNormalCoverage` 0.30 (pipe-free flat strips measure
   0.04–0.13, a true half-pipe 0.50) → accept ≥ `_pipeMinInliers` 150,
   mask OR-ed into `exclude`, `PlaneFitResult.pipePointCount` reported.
   Deep-wide pipe 2765/3732 truth points; two-pipes both pipes found
   (5282); pipe-free 0. (Round-1 figures — the fix round below
   re-measures: deep-wide 4772, two-pipes 3272 with an acceptance
   regression it records as an open item.) Radius mode-window hijack
   fixed by seeking the
   densest window over the RADIALLY-AGREEING subset only (the floor band
   under a pipe agrees radially and out-densifies the annulus).
2. **Normals on every path.** No code change needed on the live path —
   `fitPlanes` estimates normals whenever the mesh carries none, and the
   live fitter builds positions-only meshes (`live_fit.dart:177`,
   `indices: Uint32List(0)`). An earlier draft of this entry cited
   `scan_processor.dart:111–116` for the live path; that range is the
   processed-mesh constructor, not the live path (review M5). Delivered as
   a committed regression test (positions-only fits the same planes as
   channel normals; the fix round below rebuilds it triangle-free so it
   runs the exact live path).
3. **Wide floors fully claimed.** `_seedsFromSamples` seeds each offset
   cluster with the CLUSTER's own mean normal (was: the histogram-bin
   mean poisoned the flat floor's offsets). Deep-wide trench floor
   10253/36439 (28.1%, rms 34.8 mm) → 35809/36439 (98.2%, rms 3.0 mm).
4. **Statistical outlier removal.** Grid kNN (k=10, 27-cell block)
   mean-distance fence before fitting, `removedOutlierCount` reported
   separately, `unclaimedPointCount` stays honest. Catches 80–89% of
   truth outliers across the ten scenes. Two fences inside the fence: the
   spread term is floored at 1.0× the MEDIAN neighbour distance
   (`_outlierFenceMedianFloorFraction`, measured: the plain mean+2σ fence
   trimmed the 240 perimeter points of a noiseless 61×61 grid), and
   triangle-connected mesh vertices are exempt (`meshConnected` — the
   mesh vouches for its own vertices; the 6 pts/m² triangulated wall of
   the feature-steering test survived no positional fence).

**Two regressions the batch introduced, both fixed and covered by the
committed suite (1003 tests green; the two failing tests were proven green
on HEAD by stash before the fix):**
- Round-0 assignment ignored pre-fit exclusions (`blocked`), so
  fence-removed/pipe points re-entered regions (354 double-counted points
  on a plain two-grid scene, breaking `pointCount = claimed + unclaimed +
  removedOutliers + pipePoints`). Round 0 now passes `blocked: claimed`
  when exclusions exist.
- The nearest-seed rule handed shared-edge vertices to whichever plane was
  nearer by float32 noise, freezing boundaries one column inside the
  neighbour surface; the duplicate-wall merge's outline AABB then missed
  by one grid step (folded-10° wall pair). Fixed with a one-pass boundary
  polish after the grow/refine loop (`_polishTieBoundary`): a region
  member whose two best seed distances agree within
  `band · _assignTieBandFraction` (0.01; 0.6 mm at the default band)
  joins the tie member whose axis its own normal agrees with by more than
  `_assignTieAxisMargin` (0.002 — below that the dots differ by float
  dust only and the incumbent stands; coplanar mats on floors and twin
  seeds of one noisy plane must not arbitrate). The polish never touches
  unassigned, blocked or feature vertices; measured effect on the ten
  synthetic scenes: ≤ 2 points per scene.

**New constants (all "unvalidated until device-tested"):**
`_outlierFenceMedianFloorFraction` 1.0, `_assignTieBandFraction` 0.01,
`_assignTieAxisMargin` 0.002, `_outlierIsolatedMaskMaxFraction` 0.2 (fix
round). The fix round re-scoped `_pipeMarkBudget` from 40000 points to
60000 OCCUPIED CELLS and relocated `_pipeCentrePasses` 4 /
`_pipeCentreShiftEpsilon` 1e-4 into the constants block (values
unchanged); every other pipe/SOR constant keeps its tuning-iteration
value.

**Fix round (review 2026-12-14, branch `fix/trenchtwin-plane-fit`,
commits b836f0e…881ea04).** Review items S1–S4 and M1/M4/M5/M6 applied;
S5 and M7 recorded as open items below. Every behaviour change measured
before → after on the same ten scenes in both input modes.

- **S1 fence from real distances.** Mean/σ/median over distances below
  the sentinel only; sentinels never enter the population. Isolation is
  grid-relative (the 27-cell block reaches 2 cells), so a surface spaced
  just past the reach reads isolated wholesale — sentinels are masked
  only while isolation stays ≤ `_outlierIsolatedMaskMaxFraction` 0.2 of
  the cloud (the synthetic scenes' scatter sits near 0.2%; the live
  fitter's sparse snapshot floors sit near 77% and must survive), a
  cloud with no measurable distance at all makes the fence abstain, and
  the mesh-connected exemption stands. New capability: tight noise
  clusters (points with neighbours, unreachable by any isolation
  verdict) — pinned by a test that fails on the pre-fix fence and by the
  suite's live sparse-room test, which the first cut of this fix broke
  (it masked the 0.18 m-spaced snapshot floors wholesale) and the
  isolation-share gate restores.
- **S2 regression test triangle-free.** The positions-only normals test
  now fits a mesh with `indices: Uint32List(0)` — the live fitter's
  actual input — instead of an indexed mesh without channel normals,
  which never ran the estimator the live path takes.
- **S3 exclusion before histogram seeding.** `_seedsFromHistogram` takes
  the exclusion mask and `_triangleNormalSamples` skips triangles that
  touch an excluded vertex (removed outliers, detected pipes); a mesh
  without exclusions behaves bit-for-bit as before. Measured: deep-wide's
  two long walls' normals 0.020/0.005 → 0.000/0.000 off vertical.
- **S4 marking budget in occupied cells.** Marks are per cell, so the
  budget strides occupied cells (60000), evaluating each selected cell
  once with its full 27-cell block — the per-point stride skipped a cell
  once its population fell under the stride, silently starving above
  80000 usable points (stride 2) and re-reading dense cells' blocks many
  times over. A 165000-point pipe scene is pinned by test (fails under
  the old budget semantics by construction).
- **M1** `_polishTieBoundary` candidates now also respect the band, not
  only nearest + tie; **M4** centre-refinement constants relocated,
  stale "λ2 ≥ 10·λ3" comments restated to the `_pipeCurvedRatio` 6.0
  gate; **M5** live-path citation fixed (see item 2 above).

Ten-scene before → after at `voxelSizeMeters = 0.03` (harness
`zz_synth_test.dart`; `outl` = removedOutlierCount, `pipe` =
pipePointCount; ms = fit wall-clock, subject to machine load — counts
reproduced identically across three after-runs):

nrm input (per-vertex normals + indices):

| scene | unclaimed | objects | inconsistent | ms | outl | pipe |
| --- | --- | --- | --- | --- | --- | --- |
| basic | 726 → 394 | 7 → 6 | 0 → 0 | 2517 → 2443 | 397 → 438 | 2107 → 2768 |
| two-pipes | 992 → 1571 | 8 → 13 | 0 → 3 | 1758 → 1826 | 401 → 446 | 5282 → 3272 |
| pipe-free | 40 → 0 | 6 → 6 | 0 → 0 | 1512 → 1489 | 391 → 435 | 0 → 0 |
| tilted | 504 → 302 | 6 → 7 | 0 → 0 | 1173 → 1059 | 328 → 360 | 1988 → 2251 |
| low-density | 92 → 85 | 6 → 6 | 0 → 0 | 367 → 284 | 113 → 131 | 816 → 818 |
| noisy | 323 → 289 | 7 → 7 | 0 → 0 | 1529 → 1544 | 367 → 409 | 2851 → 2625 |
| cluttered | 1322 → 438 | 6 → 6 | 0 → 0 | 1358 → 1271 | 2830 → 3682 | 2164 → 2366 |
| rotated | 353 → 309 | 9 → 8 | 1 → 0 | 910 → 869 | 257 → 279 | 1383 → 1538 |
| very-low-density | 85 → 82 | 6 → 6 | 0 → 0 | 310 → 254 | 92 → 100 | 705 → 705 |
| deep-wide | 1282 → 138 | 8 → 9 | 0 → 0 | 4194 → 3623 | 608 → 671 | 2765 → 4772 |

positions-only input (the live path's input shape; pipe detection is
gated off by estimated-normal quality — pipe 0 expected and unchanged):

| scene | unclaimed | objects | inconsistent | ms | outl | pipe |
| --- | --- | --- | --- | --- | --- | --- |
| basic | 2572 → 2538 | 6 → 6 | 0 → 0 | 2149 → 2068 | 397 → 438 | 0 → 0 |
| two-pipes | 3829 → 3799 | 7 → 7 | 0 → 0 | 1709 → 1551 | 401 → 446 | 0 → 0 |
| pipe-free | 182 → 144 | 6 → 6 | 0 → 0 | 1558 → 1384 | 391 → 435 | 0 → 0 |
| tilted | 2121 → 2098 | 6 → 6 | 0 → 0 | 1005 → 972 | 328 → 360 | 0 → 0 |
| low-density | 769 → 762 | 8 → 8 | 0 → 0 | 390 → 289 | 113 → 131 | 0 → 0 |
| noisy | 24821 → 24793 | 8 → 8 | 1 → 1 | 1709 → 1400 | 367 → 409 | 0 → 0 |
| cluttered | 2943 → 2168 | 6 → 6 | 0 → 0 | 1093 → 981 | 2830 → 3682 | 0 → 0 |
| rotated | 1717 → 1700 | 6 → 6 | 0 → 0 | 860 → 652 | 257 → 279 | 0 → 0 |
| very-low-density | 820 → 817 | 6 → 6 | 0 → 0 | 277 → 211 | 92 → 100 | 0 → 0 |
| deep-wide | 3682 → 3631 | 6 → 6 | 0 → 0 | 3086 → 3077 | 608 → 671 | 0 → 0 |

Deep-wide floor coverage against truth (nrm): trench floor 35809 → 35132
of 36439 truth points (−1.9%; the pipe's exclusion band grew with the
marking fix and shades the floor at the pipe seat), tilt error 2.000° and
depth error 0.03 mm both sides; upper ground 185894 → 185886. The two
round-1 phantom horizontals (206+188 pt) became two fragments of 90+50 pt.

**Accepted with reason — two-pipes regressed** (unclaimed 992 → 1571,
accepted pipe 5282 → 3272, `inconsistentSurfaces` 0 → 3): full-cell
marking removed the accidental fragmentation the per-point stride
produced (measured: 1487 marked cells in 15 fragments before, 1859 cells
in ONE 1840-cell component after — the stride never evaluated exactly the
bridge cells that merge both pipes with the floor-junction strip). The
detector's acceptance gates then see mixed geometry across the merge and
reject candidates that fragmented marking used to fit separately; the
~2000 un-excluded pipe-surface points (mostly the locally-horizontal pipe
crests) seed three near-horizontal phantom-floor fragments that the
demotion pass counts. Marking itself grew (16584 → 18443 marked points);
the loss is in the acceptance stage. Every other scene improved or held —
deep-wide unclaimed −89% with pipe +73% — so the round ships and records
the component-merge behaviour as the open item below.

**Fit-time cost** (state at the end of R31, after the speed pass of
2026-12-15; desktop, test JIT — nothing ran on a phone). Three heads
measured in one sitting with one harness (never committed; voxel 0.03 m;
the corridor scan's two fits are the same calls as in the earlier timing
runs), interleaved over five rounds so that the machine's load falls on
all three heads alike: `main` ad24d95 (the same `plane_fit.dart` as
b610643), the head before the speed pass 5b47ef1, and the head after it
63b25ea. Medians of five runs in ms; the five runs of a case spread by
8% at the median, a quarter of them by more than 12%. Min..max and the
raw rounds:
`/tmp/opencode/structura-checks/speed-verify-orch/timing-table.txt`.
"Live-style" is the fit without seeds, provisional, live pass — the
shape of a live fit before any plane is known — run on the saved
triangulated meshes, whose normals come from the winding. The phone's
live fit takes another path for its normals: second table.

| real scan | fit | main | before pass | after pass | after / main |
| --- | --- | ---: | ---: | ---: | ---: |
| Corridor_2C, 76827 points | final, saved seeds | 161 | 346 | 303 | 1.9× |
| Corridor_2C | live-style | 56 | 230 | 202 | 3.6× |
| 7_Corridor_v01510, 103016 points | live-style | 298 | 654 | 459 | 1.5× |
| 2_Base, 38711 points | live-style | 134 | 265 | 207 | 1.5× |
| 3_Ceiling, 16768 points | live-style | 55 | 127 | 101 | 1.8× |

The phone's live fit does not take the path of the "live-style" rows:
its meshes carry no triangles (`live_fit.dart:177`), so the fit
estimates normals instead of reading the winding. The four scans were
timed once more that way on 2026-12-15 (the same harness with an empty
index buffer, five rounds interleaved, load 5–8; `timing-notri-*.txt`),
medians of five in ms:

| real scan | fit | main | before pass | after pass | after / main |
| --- | --- | ---: | ---: | ---: | ---: |
| Corridor_2C, 76827 points | live, no triangles | 174 | 432 | 411 | 2.4× |
| 7_Corridor_v01510, 103016 points | live, no triangles | 214 | 486 | 447 | 2.1× |
| 2_Base, 38711 points | live, no triangles | 89 | 185 | 160 | 1.8× |
| 3_Ceiling, 16768 points | live, no triangles | 105 | 154 | 139 | 1.3× |

| synthetic scene (points) | normals: main | before | after | after / main | positions only: main | before | after | after / main |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| basic (224655) | 485 | 1524 | 961 | 2.0× | 370 | 1552 | 914 | 2.5× |
| cluttered (198800) | 413 | 1167 | 754 | 1.8× | 309 | 1036 | 740 | 2.4× |
| deep-wide (350267) | 848 | 3037 | 2148 | 2.5× | 592 | 3137 | 1966 | 3.3× |
| low-density (64278) | 96 | 270 | 268 | 2.8× | 98 | 279 | 275 | 2.8× |
| noisy (209729) | 421 | 1361 | 792 | 1.9× | 314 | 1261 | 817 | 2.6× |
| pipe-free (223741) | 422 | 1341 | 773 | 1.8× | 312 | 1478 | 750 | 2.4× |
| rotated (144536) | 258 | 737 | 494 | 1.9× | 197 | 744 | 474 | 2.4× |
| tilted (182965) | 371 | 994 | 690 | 1.9× | 265 | 921 | 597 | 2.3× |
| two-pipes (225974) | 490 | 1455 | 850 | 1.7× | 320 | 1390 | 751 | 2.3× |
| very-low-density (51624) | 120 | 239 | 230 | 1.9× | 78 | 219 | 226 | 2.9× |

The speed pass (8baaed4, 9e56bed, b4082f4, 63b25ea: 23 code hunks in
`plane_fit.dart`; 30 more hunks are `dart format` only) replaces the map
of cell lists in `_PointGrid` with flat typed arrays and a dense slot
table, lets the statistical fence's neighbour walk visit the own cell
first and skip cells that cannot hold a k-th nearest neighbour, shares
one grid between the fence and the pipe stage, and backs
`_NormalSamples` with `Float64List`s.

Against 5b47ef1 it takes 12% off the corridor scan (both fits), 20–30%
off the three other real scans and 29–49% off eight synthetic scenes in
both input modes, and leaves low-density and very-low-density within the
noise (0.96–1.03×). On the phone's path (the second table) it takes
5–14 % off all four scans.

Not one fitted result changed. 29 cases — the ten synthetic scenes in
both input modes, the corridor scan's final fit with saved seeds and its
live-style fit, three more real scans live-style, and the four real
scans once more as meshes without triangles (the live fitter's input;
compared at 9c84965 on 2026-12-15, while the pull request was drafted)
— give a bit-identical `PlaneFitResult.toJson()` at 5b47ef1 and at the
head after the pass (63b25ea for the first 25, 9c84965 for the four);
the twenty
synthetic inventories and the corridor scan's final inventory also equal
the stored reference inventories of the pipe-fix round
(`pipefix-after-{nrm,pos}/run1`, times masked).
`PlaneFitResult.toJson()` carries every object's figures and counts but
no per-point assignment: that the same points went to the same objects
is inferred from it, not compared. `flutter analyze`: 58 issues, 0
errors, as before; 1008 tests pass.

Still slower than `main` on every case. The working target for the pass
— at most twice `main`'s time on each case — is met on the corridor
scan's final fit, the three other real scans and eight of the ten scenes
with normals (basic at 2.0×, on the line); it is missed on the corridor
scan's live-style fit (3.6×), deep-wide (2.5× with normals, 3.3×
positions-only), low-density (2.8×) and every positions-only scene
(2.3–3.3×). The live fitter refits about once a second during a scan
(Android only) and normally starts from the previous fit's planes, so a
live-style row is the cost of its first fit; without triangles the
corridor's live fit misses it at 2.4×. Not attempted, by the
worker's report (`SPEED-REPORT.md` §5 and §9): the pipe stage's own
arithmetic (cell marking, corner filter and cylinder fits — named there
as the next candidate), a different neighbour structure for the fence or
sampling ahead of it (both out of scope for a pass that must not change
a result), and product gates on the live path (a product decision). Two
further §9 decisions, carried after review round 3 named them: commit E,
typed seed arrays for `05.assign` and `07.polish` — 63 ms and 15 ms by
the report's profile, so tens of milliseconds against a real identity
risk around the region member lists — skipped on risk/benefit; and the
pre-existing 1-ulp binning inconsistency, the query walks binning by
`(px / cell).floor()` and the build by `(x * (1 / cell)).floor()`, left
exactly as it was because "fixing" it would change neighbour sets, and
so results.

**Verification figures:** committed suite 1008 tests green on the
branch's first base (4 added by the fix round, 1 by the
merged-component round); after the rebase onto `main` ad24d95, 1024 at
b45ff43 — `main`'s 15 capture tests and one by review round 3 added;
after the second rebase, onto `main` a5dcd7c (with #52), 1031 at 513f80e
— the 7 tests #52 adds net; no test file is touched by both branches;
`flutter analyze` 0 errors, 58 issues on the committed tree;
stash-proof: the noise-cluster test fails on the pre-fix
fence, all pass fixed; the live sparse-room regression was caught BY
the suite against the first cut of S1; the merged-component test fails
on the pre-fix acceptance (mask 1987 > 1732) and passes fixed.

**Open items:**
- **S5 sidecar seam.** `unclaimedPointCountFor`
  (`lib/vectorize/persistence.dart:181`; callers
  `lib/review/review_bundle.dart:147`, `lib/storage/scan_store.dart:220`)
  still returns `pointCount − Σinliers`, so the sidecar's unclaimed
  includes outlier and pipe points while `PlaneFitResult` excludes them.
  Resolve before a UI reads either number: persist and subtract, or
  rename.
- **M7 thin cylindrical furniture.** Legs, rails, cables in 0.02–0.10 m
  are excluded like pipes and produce no object — by design and on by
  default. Confirm wanted on the final pass on device.
- **S4 leftover — merged-component acceptance, RESOLVED (round
  2026-12-14, commits e962c77…abbc2ad).** The loss was in the
  acceptance stage, not marking: round-1 seed fits walked their radius
  outward pass by pass (0.052 → 0.077 → 0.094 measured on two-pipes),
  each pass re-reading a floor band that out-densifies the pipe arc,
  until the radius left the acceptance window and the pipe died;
  thin-pipe seed blocks (34–65 radially-agreeing points) had their
  radius mode hijacked by the same band because the agreeing-subset
  mode only engaged above the 150-inlier floor. Growth now refines the
  centre only (radius frozen at the seed hint), the seed radius reads
  the densest-annulus mode over the radially-agreeing subset from
  `_pipeAgreeCoreMinPoints` 24 points (≥ 0.25 share), and mask marking
  runs an outward-facing capture filter (signed radial dot ≥
  `_pipeCaptureNormalDotMin` 0.35) — the fit's own gates stay
  orientation-blind; capture filtering inside the fit amputated growth
  (accepted pipe 7109 → 409 measured) and was reverted. Two-pipes nrm:
  accepted truth pipe 2784 → 5000 of 6362 (pipe10 0 → 2216, pipe11 2784
  held; raw mask 3272 → 5000), non-pipe points taken as pipe 488 → 0,
  unclaimed 528, floor coverage 13960/13960. Objects 10 against the
  goal's 8: four of them (79–167 points, 507 in total) are longitudinal
  bands of pipe surface on the upper flanks that are not inliers of any
  accepted fit — the capture loop visits only the accepted fit's
  inliers, so `_pipeCaptureNormalDotMin` cannot reach them; three are
  `unclassifiedPlane` at confidence ≤ 0.24, one is `wall` at 0.295 and
  reads as a second surface 0.27 m off the long wall (open item below).
  Deep-wide nrm: truth pipe 3404 of 3732 held, non-pipe 1367 → 0 (one
  unlabelled outlier stays masked at both heads), floor coverage
  36439/36439. The eight other scenes: no truth pipe point lost (noisy
  +390), non-pipe in the mask 232–777 → 0 on each of the seven that held
  any (the four outliers among them, truth label −1, stay masked). This
  round leaves the positions-only path byte-identical and the real scan
  Corridor_2C identical (30-line object listing; no pipe is accepted
  there). That statement covers this round only: the review-fix round
  before it changes the outlier fence (S1), the seeds on indexed meshes
  (S3) and tie assignment (M1) on every scene, by design. Pinned by
  `test/plane_fit_two_pipes_test.dart` (two touching half-pipes whose
  marked cells form ONE component: 1987 masked on the pre-fix code vs
  the 1732 the purity assert allows, 1688 on the fix). The committed
  165 000-point pipe scene's mesh wound its derived normals INTO the
  axis — an orientation no scan produces; corrected to wind outward
  so the scene tests the detector, not the mesh convention.
- Device validation of the isolation-share gate (0.2) and the cell
  budget (60000 cells) on real scans.
- Device validation of the pipe acceptance constants. The capture filter
  `_pipeCaptureNormalDotMin` 0.35 and `_pipeAgreeCoreMinPoints` 24 rest
  on synthetic scenes whose pipe normals are exact radial directions.
  Below 0.35 the floor is excluded by geometry alone; above it the
  filter measures fit accuracy, and nothing but two synthetic scenes
  supports the value. The final pass takes its normals from triangle
  winding (Android) or ARKit anchors (iOS); "faces the sensor" is a
  convention there, not a guarantee. Where it breaks, the filter refuses
  the point and the pipe stays unmasked — it fails safe, never to a
  wrong mask.
- Pipe-surface bands left as small objects (two-pipes: four objects, 507
  points, one labelled `wall` at confidence 0.295, 0.267 m off the long
  wall). Fold them in the classifier, the `wall`-labelled one first. Not
  probed yet: why the accepted fits skip those flanks — unmarked,
  non-members, rejected candidates or outside the shell tolerance.
- Trench wall holding pipe points (two-pipes: 327 pipe11 points inside
  the wall object; its rms is 41.78 mm here, 44.93 mm at 72ea796, and
  was 3.01 mm at 3058f5c only because those points then sat in junk
  fragments; the plane stays within 4.6 mm of truth).
  `_mergeDuplicateWalls` measures its gap, `duplicateMaxGapMeters` 0.30,
  at the midpoint of the centroids, so a wall-class region fitted to a
  pipe flank 0.26–0.41 m off the wall merges when its outline overlaps.
  Inferred from the numbers and the tolerances, not probed. Candidate
  fix: test the union's spread against the larger member's rms, or the
  gap inside the overlap.
- Round-1 review items M2 and M3, carried, not applied. M2: the
  duplicate-seed test compares the offset `d` across seeds with
  different axes; comparing the plane gap at the cluster centroid as
  `_seedDuplicatesRegion` does changes which seeds are deduplicated, so
  it needs its own measured round. M3: `_pipeMinAngularCoverage` 0.55
  sits just above a half-pipe's nominal 0.50, and the committed
  half-pipe test passes on centre offset or bin rounding — the margin is
  unquantified; a ~140°-arc test would pin it.
- Objects that match nothing in the truth, channel normals, at 5b47ef1
  (each scene's fit compared with its truth, one rule for both heads):
  ten on four scenes — deep-wide 90, 50 and 53 points, rotated 90 and
  83, tilted 61, two-pipes 167, 161, 79 and 100 — against 40 on nine
  scenes on `main`: 34 unclassified planes, 18 of them also phantom
  horizontals; five further phantom horizontals, classed `ground`; and
  one second fit under a wall role. The 53, 61 and 100-point ones are
  classed `wall` and read as a second surface of a wall (0.85 m, 0.65 m
  and 0.27 m off it). Every named wall has an object; apart from those
  three second surfaces, the largest position error of a wall fit is 4.6
  mm (two-pipes, the wall above) and the next largest 2.3 mm
  (low-density). Counted with `unmatched.py` on the comparison JSONs
  (`/tmp/opencode/structura-checks/speed-verify-orch/unmatched.txt`).
- **F1 the live fit on real scans is not `main`'s** (found on 2026-12-15
  while the pull request was drafted; no report, review or earlier part
  of this entry compares live objects on real scans with `main`). On
  the phone's path — the live fitter's meshes carry no triangles, so
  the normals are estimated (`live_fit.dart:177`); no seeds,
  provisional, live pass — `main` ad24d95 against 9c84965 gives:
  Corridor_2C 12 → 14 objects, unclaimed 12676 → 22714, wall inliers
  43571 → 33299; 7_Corridor_v01510 18 → 16, unclaimed 19054 → 14663,
  wall inliers 46932 → 56921, its sheet-pile object (2976 points)
  gone; 2_Base 7 → 7, unclaimed 21707 → 22484; 3_Ceiling 8 → 9,
  unclaimed 5766 → 5903. The fence removes 6, 15, 26 and 7 points; no
  pipe is set aside. The speed pass leaves this path bit-identical
  (5b47ef1 against 9c84965, all four scans), so the change is the
  pipe-fix and review-fix rounds'. The planes of the largest live
  objects move between the heads: `main`'s corridor ceiling (9724
  inliers, 94 mm rms) has no counterpart within 5° and 50 mm of the
  head's (8990, 37 mm). Against the same head's final fit of the
  corridor (29 objects) only 2 of 12 (`main`) and 2 of 14 (head) live
  objects match under that rule: the live fit is a rough preview on
  both heads (rms 20–266 mm). The final fit with saved seeds on the
  corridor keeps its 29 objects, same classes, same order — unclaimed
  7341 → 7339, the fence removes four vertices no triangle connects,
  two walls lose one point each, confidence and extent covered move
  from the fifth decimal on. Mechanism not probed. The steady-state
  live fit (live pass seeded from the previous fit's planes) is
  measured on neither head. Open: device validation of the live
  preview against v0.15.11. (`compare-real.txt`, `compare-notri.txt`.)
- **F2 two diagonal objects on the positions-only synthetic scenes**
  (found on 2026-12-15 while the pull request was drafted; present at
  5b47ef1 and at 9c84965, not on `main`, in no report or review).
  `noisy` gains a `wall` object of 3119 inliers — confidence 0.368,
  rms 34.8 mm, 11° off the long wall, a fifth of its outline covered —
  and `two-pipes` an unclassified plane of 2216 inliers — confidence
  0.121, 5.6 % of its outline covered. By the distance of the truth
  points to each fitted plane (inferred, not a per-point match) the
  first holds wall (1626), ground (684) and floor (642) points within
  30 mm, the second pipe11 (1569), wall (1391), ground (1141) and
  floor (657) points within 20 mm: planes that cut across the trench
  corner. Under the one rule the positions-only count is 5 objects /
  28990 points on three scenes on `main` → 2 / 5269 on two at the
  final head (tilted 2 / 17241 and deep-wide 2 / 8222 gone; noisy
  1 / 3527 → 1 / 3053); the rule does not list these two, since 3119
  is 32 % of its role's largest fit. Against them: tilted's trench
  floor 1609 mm → 2.3 mm and its ground tilt error 0.59° → 0.03°;
  unclaimed 140951 → 42450. Mechanism not probed. (`unmatched-pos.txt`,
  `cmp-pos-head.summary.txt`.)
- **Review round 3 (2026-12-15; `trench-review-3.md`, on the speed pass
  and the review-2 commit): no blocking defect, merge after its items.**
  Dispositions, as applied:
  - *Should-fix, "18 of them also phantom horizontals" → 17: declined.*
    The review's own source, `unmatched.txt` lines 14–23, tags 18
    unclassified planes `phantom-horizontal` — basic 373, 327; deep-wide
    4144, 520, 501; noisy 323, 303, 279, 253; rotated 215, 191, 181,
    163; tilted 265; two-pipes 502, 484, 334, 309 — and its list leaves
    out two-pipes 484; 18 and 16 plain make the 34. Recounted by
    script on 2026-12-15; the figure above stands.
  - *Minor 1, the dense slot-table guard multiplied before it compared:*
    fixed in b45ff43 with the review's expression,
    `dimX <= cap ~/ dimY ~/ dimZ`, and a test that clamps the occupied
    box to the full packed-key range — `RangeError (length) …
    -9223372036854775808` at the allocation on the old code, passes
    now. No fitted result can change: the two guards differ only where
    the old one threw.
  - *Minor 2, two profiler-share comments wider than the profiles:*
    scoped in the same commit, comment-only.
  - *Minor 3, two §9 decisions missing from "Not attempted":* carried
    above.
  - *A6, the commit messages:* the review called them history, nothing
    to change. They were still unpushed, so the two overclaims were
    corrected in the messages before the push of the rebased branch
    (the typed-array commit no longer names "assignments"; the kNN
    commit's message names the coordinate range its nudge argument
    holds for). Trees and author dates unchanged.
  - *What the review could not judge* — the int64 wrap and the profile
    shares, both argued from semantics — the wrap is now executed
    (minor 1) and the shares re-read from the stored logs (minor 2);
    the device items are the limits in this entry and in the release
    notes.
  Identity after these changes: 29 of 29 cases bit-identical to the
  stored dumps of the reviewed head, 9c84965, taken before the rebase
  (25 final-fit cases in both input modes and on the real scan, 4
  live-path). Hashes in this entry name the rebased
  commits: the branch was rebased onto `main` ad24d95 on 2026-12-15,
  every rebased commit's tree being the old tree plus `main`'s 21
  changed files (none under `lib/vectorize/` or `lib/model/`; checked
  commit by commit), so the evidence taken at the old hashes holds for
  these.
  A second rebase the same day, onto `main` a5dcd7c (after #52, the
  far-depth switch), went without a conflict: `git range-diff` finds the
  20 patches equal, every rebased commit's tree is the old tree plus
  exactly the seven files #52 changed (none under `lib/vectorize/` or
  `lib/model/`; checked commit by commit), and all 29 cases were run
  again at the rebased head — bit-identical to the same stored dumps.
  The hashes in this entry are the ones after that rebase.

**Known seams (documented, not hidden):** the synthetic-scene fence is
mesh-blind (positions-only harness input), so its numbers include fence
removals on true noise only; `unclaimedPointCountFor` (persistence.dart)
derives unclaimed from `pointCount − Σinliers` and does not yet subtract
`removedOutlierCount`/`pipePointCount` — the sidecar gap is left to the
sidecar owner.

### R32 — Capture: scan-area-full marker, mini-map, far-depth weight from 4 m, iOS limited-tracking gate
**Branch `feat/scan3d-capture`.** Four capture-side changes taken from the
Scan3D survey (every scan3d figure is their claim, not reproduced here).
Kotlin and Swift were first compiled by the CI of the pull request; nothing
of the four ran on a phone.

1. **"Scan area full" marker.** The plumbing existed (`voxelFill` /
   `voxelCapReached` in the progress event, a text warning on the scan
   screen); the gap was a marker over the camera view. `_VoxelCapMarker`:
   a red-bordered pill in the status-chip family, wrapped in
   `IgnorePointer`, shown while live and the cap is reached, left-aligned
   in the HUD row (the HUD column stretches its children: without the
   `Align` the pill was a full-width bar). Android only — iOS has no voxel
   cap (its geometry is ARKit's anchor set) and never sends the key. An
   event without the keys never clears a set state: the cap holds for the
   session. Tests: `test/capture_scan_area_full_test.dart`.
2. **Mini-map of scanned area and walked path.** Android publishes
   `walkPathXZ` (a point is kept when the camera's ground position moves
   more than 5 cm from the last kept one; at most 1200 points, then every
   other point is dropped, the newest kept) and `gridExtentMeters` (the
   fused grid's footprint, a read-only view) in the existing throttled
   progress event, appended after the historical keys. Dart keeps a
   payload only when it is well formed (an even-length path, exactly six
   extent values), clears it on Retry, and shows the 132 px card and its
   toggle only when map data exists — builds without the keys (iOS, older
   Android) show nothing. Tests: `test/capture_mini_map_test.dart`,
   `WalkPathMiniMapTest.kt`.
3. **Distance weight for Android depth beyond 4 m.** Measured offline on
   three Android recordings: the dominant-plane depth residual stays flat
   (0.8–0.9 cm at every distance); what collapses past 3–4 m is ARCore's
   reported confidence (normalised, 1–2 m = 1.0: 3–4 m 0.41, 4–5 m 0.19,
   ≥ 6 m 0.06) and the valid-pixel share. New pixels beyond the start of
   the band therefore count less: full weight to
   `distanceWeightStartMeters` 4.0, linear down to `distanceWeightFloor`
   0.25 at `distanceWeightEndMeters` 6.0, flat beyond
   (`distanceWeightScale`: exactly 1 when the weight is off). Voxel size,
   weight cap and the update formula are untouched;
   `IntegrationStats.distanceWeighted` counts the discounted pixels. The
   range gate and the presets stay as they were. ON by default — the
   owner's order reads "less weight for Android depth beyond 4 m"; the
   implementation had started the band at 3 m and was moved to 4 m after
   the review — and switchable: an optional `distanceWeight` boolean on
   the start call, the four fields on the replay call; `false` is the
   exact pre-weight integration. STR1 is version 5 on Android from this
   branch (four more fields in the settings block, 13 bytes); the reader
   accepts versions 1–5; iPhone recordings stay version 4. A recording
   below version 5 replays with the weight OFF: it was captured at full
   weight and must reproduce what the phone did (the review caught that
   the first version replayed them weighted). The committed fixture
   `test/fixtures/frames.str1` is regenerated and the Dart contract test
   pins version 5. NOT measured as a fusion outcome: the weight was never
   replayed and no scan was taken with it.
4. **iOS refuses geometry from `.limited` tracking frames.** Before: mesh
   anchors, keyframes, feature points and the live preview were taken
   regardless of the tracking state (only the frame recording was gated —
   "their pose would be meaningless"). Now `lastFrameTrackingNormal`,
   written from the frame callback's existing verdict, gates the anchor
   callbacks (an anchor keeps its last normally tracked shape; removals
   stay unconditional), the keyframe capture, the feature accumulation
   and the preview snapshot — Android parity: its fused-geometry feed
   runs only while TRACKING. On the false→true transition the anchors
   ARKit holds at that moment are re-added, so a patch added during a
   `.limited` stretch leaves no permanent hole; the flag is reset when a
   session starts, is interrupted or is torn down. `sessionStats.onFrame`
   stays ungated (the honest per-state measurement).
5. **The far-depth weight switch in the capture setup sheet.** The owner's
   decision of 2026-12-15: a switch in the capture setup sheet, Android
   only, shown for Room and Outdoor (hidden for Object — that preset caps
   depth at 2.5 m while the band starts at 4 m, so the switch can change
   nothing in an Object scan). Default ON; OFF sends `distanceWeight:
   false` on the start call, ON sends nothing; the choice is never reset
   by a mode change. Tests: `test/capture_setup_sheet_test.dart`,
   `test/capture_screen_test.dart`.

**Found by review, fixed before the merge:** three JVM tests compared at
more precision than their Float inputs carry; the replay of old
recordings; the band start; the two holes in the iOS gate (a refused
anchor was never reconciled, the flag was never reset); the marker
layout; comments that cited files outside the repo.

**Open:** the weight is still not validated on a device, with no outcome
measurement. iPhone recordings pick up the weight only when their writer
moves to version 5; the mini-map is Android only.

**Owner's decision of 2026-12-15**: the far-depth weight stays ON by
default. It is not validated on a device — no scan was taken with it and
none was replayed as a fusion result; the band follows the order, its
numbers follow a measurement of ARCore's reported confidence by distance
above. The weight gets a switch in the app, ordered the same day; it is
in v0.15.12 as item 5 of R32, hidden for Object scans (their preset caps
depth at 2.5 m, while the band starts at 4 m).

### R33 — iOS capture: landscape colour projection, depth-consistency gate, blended views, 144-view keyframe ring, point-cloud sign
**Branch `dev`.** v0.15.13's answer to the external review of the iOS
capture pipeline (2026-12-16), opened by the owner's report that the
corridor scan is "nowhere near the quality of dot3d". Every number below
was measured on one take, the owner's `8_Corridor_2C` (app v0.15.11,
1,645 recorded frames at 10 Hz, 164.4 s, 76,827 saved vertices), whose
colour path is byte-identical to v0.15.12. Sources: the M1 colour
measurements, M6 cloud sign and M7 colour simulation, all on the
recording and the saved mesh. The Swift was first compiled by the CI of
the pull request; nothing of it ran on a phone.

1. **Colour read: a landscape pinhole projection.** Before, both sampler
   classes asked `ARCamera.projectPoint(.portrait)` for coordinates and
   read them on the landscape `capturedImage`, so every exported colour
   was read 90° off (M1, all 1,645 frames × 67,586 non-fallback
   vertices): the transposed read is within 8 levels of a stored colour
   on 75.6 % of them, the true position on 63.2 %; its best-matching
   frame lies in the keyframe-ring window on 47.2 % against 32.7 % (base
   rate 38.3 % — the true position scores below it, which refutes the
   no-bug hypothesis). Cross-frame spread of the read at one vertex
   (M7, median per channel): 15.7/14.7/13.1 levels at the true position,
   40.3/42.1/38.8 transposed. Now `CameraModel`: column = cx + fx·X/z,
   row = cy − fy·Y/z in the camera frame (+X right, +Y up, −Z forward).
   Not measured: an exact-pixel proof, impossible from the recording
   (keyframes are taken at 60 Hz, it keeps 10 Hz).
2. **Depth-consistency gate.** A view's colour counts for a vertex only
   if that view's LiDAR depth map agrees the vertex is the surface it
   saw: the 3×3 depth window around its ray, tolerance 2 cm + 2 %; no
   valid sample in the window counts as agreement; a sampler without a
   depth map counts as agreeing. Measured: under the old rule 72.8 % of
   the saved vertices were coloured from a keyframe whose depth
   contradicts the read position (M1). In the simulation (item 3) the
   gate alone takes the median deviation from 29.3 to 21.9 levels.
3. **Blended colour, variant D2 of the simulation.** A vertex's colour
   is the score-weighted mean of the best 4 agreeing views (score =
   facing ÷ distance, facing > 0.05 as before); if none agrees, the
   single best view that merely saw it; if none saw it, the fallback
   grey (180,176,170). Measured (M7: 63 keyframes by the app's rule on
   the 10 Hz poses; oracle = median true read over depth-consistent
   keyframes, covering 82.08 % of the vertices) — median deviation from
   the oracle in levels, and share of vertices more than 40 levels off:
   the app's rule 83.6 and 76.33 %; true read, FIFO of 24: 33.4 and
   41.65 %; all 63 views: 29.3 and 36.94 %; all + gate: 21.9 and
   25.86 %; all + gate + blend of 4: 15.5 and 15.14 %. Neighbourhood
   spread (median std per channel, independent of the oracle): stored
   v0.15.11 colours 12.4/12.9/12.6, D2 6.7/6.4/5.9.
4. **Keyframe ring: 144 views, evicted by redundancy.** A stored view
   holds a 640-wide colour grid plus its depth map, 0.66 MB (v0.15.12:
   the full 1920×1440 planes, about 4 MB), so the cap rose from 24 to
   144 views at the old budget, about 95 MB. Measured: the FIFO ring of
   24 held only the last 62.9 s of the 164.4 s take, and 37.26 % of the
   saved vertices were last seen before it starts (M1); 12.03 % of the
   saved corridor vertices carry the exact fallback colour; share of
   vertices seen by any view (M7): FIFO of 24 74.19 %, of 48 89.88 %,
   all 63 90.53 %. Over the cap the view with the closest neighbour now
   gives way instead of the oldest. Not measured: the new ring on a
   device, and the export's time with 144 views.
5. **Not measured: three extensions beyond the simulation.** The
   simulation ran on recorded frames only; these three were not in it.
   - The eviction distance counts a turn at the capture rule's exchange
     rate (30° = one spacing step); by position alone a pan on the spot
     would lose eleven of its twelve views.
   - The live preview's current-frame sampler applies the same gate.
   - The live preview consults only the newest 48 views
     (`liveKeyframeLookback`); the export reads the whole ring. A surface
     no recent view saw can look grey live and be coloured in the export.
6. **Point cloud: the camera-Y sign in `fuseCloudToBlob`.** The row
   offset entered camera Y with a plus, so the STC1 cloud was mirrored
   top-bottom. Measured (M6): recorded depth back-projected with
   row = camera −Y lands on the saved mesh with a nearest-neighbour
   median of 1.7–6.8 mm on 9 frames; with the old sign, 2.0–45.1 mm.
   Severity minor: the cloud is archived as `raw_cloud.stc1` and feeds
   the confidence statistics; no exporter emits it.
7. **Unchanged on purpose.** BT.601 full range (the recording's Y plane
   spans the range: min 0–2, max 186–255, p99 158–253 across the sampled
   frames, M6). No exposure or white-balance normalisation: per-keyframe
   luma gain made the cross-frame spread of the read worse (20.6/18.5/
   15.8 against 15.7/14.7/13.1, M7) and the neighbourhood spread worse
   in all three pairs where it was tried (E1–E3 against D1, C2, C1:
   R-channel std 7.1–7.4 against 6.3–6.5 levels); it scores better only
   against the oracle, which is itself luma-normalised (15.2 against
   20.8, 19.2 against 25.6, 25.7 against 31.2 levels). The warm cast
   stays (policy, R27), and there is no on-device depth fusion.
8. **Rounding.** Colours are rounded to the nearest byte instead of
   truncated (a blend gives fractional levels): at most 1 level.

**Compiled by CI only, nothing run on a phone.**

**Release note.** Merged as #54 with both checks green. Its iOS build was the
first compile of the Swift and stopped at one error (`SIMD3<Float>.repeating`
in `bestColor`, corrected to `.zero`). Released in v0.15.13.

### R34 — Points are the scan: iOS on-device fusion, STR1 version 6, per-point sample counts and classes in the exports
The code of this release is carried by six pull requests: #57 (Dart model,
codec, origins, exports), #58 (Android STR1 v6 writer/reader, replay
overrides, fixtures, phase-0 sweep), #60 (Android per-voxel sample count →
STC1 flag `0x4` + `pointCloudOrigin`), #59 (Dart follow-up: scale once,
points follow the straighten snap, export-time class claims, the store's
write order), #56 (iOS STR1 v6, fusion on the device, floor-corrected
pose, class per point) and #61 (the version-6 sample of the iOS pipeline
on `main`, read and replayed by an Android JVM test). Measured where: the
JVM gate on this machine and on GitHub's runners, the Flutter suite and
`flutter analyze` on one Linux machine, both CI workflows on GitHub.
Nothing of this ran on a phone.

Where this entry cites `CONTRACT.md`, a plan, `STATE.md` or a review report,
it cites the working files of this round, which are not part of the
repository; the sentence carries the fact itself. The version-6 recording as
the iPhone writes it is described in `docs/IOS-CAPTURE-SPEC.md`.

1. **Points are the scan.** A point cloud with its own origin stands
   beside the mesh (CONTRACT.md section 1): `pointCloudOrigin:
   "fused-voxels"` marks a cloud that IS the scan's geometry — iOS: the
   mean of every valid depth sample of every fused frame per voxel;
   Android: the Surface Nets vertices of the fused field — and an
   absent key keeps today's inference. A cloud of zero points is never
   `fused-voxels`.
2. **One contract, two writers, two readers.** STR1 version 6 (binary
   settings block, header JSON, per-frame light / pose-correction /
   second-depth sections behind their flag bytes) and STC1 with the
   sample-count section (`0x4`) follow CONTRACT.md. The proof is a JVM
   test on a sample of the iOS workflow (MEASURED on runners and on one
   machine, never on a phone). MEASURED by the orchestrator on
   2026-12-18: the recording of the iOS workflow's harness is
   byte-identical from Linux and from GitHub's macos-15 runner (the
   workflow's runs 50233578941 and 50235159091 upload it as
   `ios-recording-sample`: 96,489 bytes, sha256
   `3ca0d328fde04eeceefee96885e8626308a63c89752d4cf4700873e12ee4f1b0`).
   The committed `test/fixtures/ios_sample.str1` is those bytes (pull
   request #61); a JVM test reads it with the Android reader and
   replays it through the Android engine — through the production call
   the iOS header contributes `voxelCap` 1000 and `poseCorrection`
   true. Its frames are the harness's synthetic ones: never recorded on
   an iPhone.
3. **Fusion on the device (iOS) and the per-voxel sample count
   (Android).** iOS fuses every valid depth sample of every fused frame
   per voxel (voxel-mean) with a per-voxel sample count, mean
   confidence and mean colour (#56). Android carries the count into the
   cloud: a Surface Nets vertex's count is the rounded mean of its
   cell's 8 corners' counts, at least 1 (#60). What the count is: one
   observation = one depth sample's update of one voxel in the
   truncation band — in the default mode a count of band updates, NOT a
   count of distinct depth samples (one sample can update one voxel
   more than once; the review of #60).
4. **The floor correction, stored apart from the pose.** iOS estimates
   the floor per frame (its own depth fit, else the platform's
   horizontal plane anchor, else carry-over) and rotates the pose so
   the floor's normal is world up; the corrected pose feeds the fusion
   and is recorded in the contract 4a pose-correction section beside
   the platform pose, which stays unchanged (#56). Android has no
   per-frame floor estimate in this round: its live writer sets
   `hasPoseFix = 0`; its reader reads the section and its replay uses
   it where present (CONTRACT.md section 7, #58).
5. **The exports from points and the class code per point.** Per-point
   `sampleCount` and `pointClass` reach LAS, E57, PLY and PTS (#57,
   #59): LAS folds the app-only codes ≥32 to 1 (its 5-bit class field
   cannot hold them) and carries no sample count (no slot in point
   format 10); E57 carries both in two non-standard prototype elements;
   PLY appends two properties; PTS appends two columns. The codes
   follow CONTRACT.md section 3 (LAS-aligned: 0 none, 2 ground/floor,
   11 road, 32 wall, 33 ceiling, 34 door, 35 window, 38 furniture);
   #59 adds the export-time claim — a saved fitted plane claims
   unclassified points within its band and footprint.
6. **The lenient header rule of the Android reader and the band 4 / 6 /
   0.25 the iOS writer states.** A distance weight that is OFF may
   carry any band; when OFF and the band is not valid, the Android
   reader's defaults (4 / 6 / 0.25) apply; ON with a not-valid band is
   still refused (#60, item B-0). The iOS writer states band 4 / 6 /
   0.25 with the weight off (#56, fix J-3). Why: the interop defect
   found on 2026-12-18 — the Android reader refused the iOS version-6
   recording because of the 0 / 0 / 0 band it carried with the weight
   off.
7. **Scale once; the calibration; the straighten pass on the points and
   its undo.** `Scan.scaledBy` scales mesh, points, planes and fitted
   objects once (#59), and the viewer hands the scaled primitives to
   the scan, so the export-time claims hold after a calibration. A
   straighten of a `fused-voxels` scan snaps the points together with
   the mesh; the straighten backup archives the cloud as
   `cloud.raw.stc1` and Undo restores it exactly (positions, colours,
   confidence, sampleCount, class; origin stays `fusedVoxels`) (#59).

Open after this release:
- (a) Nothing of this release ran on a phone; the twelve acceptance
  rows of the two plans (`IOS_PIPELINE_DOT3D_PLAN.md` section 4,
  `ANDROID_PORTABILITY_DOT3D_PLAN.md` section 5) stay open until a take
  of a place Dot3D has scanned (STATE.md, section "Still open after
  this round").
- (b) The per-voxel sample count is a count of band UPDATES in the
  default mode, not of distinct depth samples; whether it should count
  one per voxel, pixel and frame is the OWNER'S decision — not changed
  (STATE.md lines 48-51).
- (c) The review of #59 left four findings for later
  (`review/DART2_DELTA_REVIEW_REPORT.md`; line numbers as that review
  read them at `290b80d`): MINOR 2 — a half-written straighten backup
  is offered and applied (`scan_store.dart:336-356`, `:410-413`);
  MINOR 3 — what the new tests miss (the restart path of Undo in the
  viewer; the old-format case; the race test carries no primitives);
  NIT 5 — no sidecar version bump (`formatVersion` 1,
  `persistence.dart:72`, `:92`); NIT 7 — a calibration between
  straighten and undo puts the unscaled backup back.
- (d) A flaky test on CI, open: `test/vectorize_phase1_test.dart` — its
  `tearDown` deletes the test's temporary directory and the delete
  failed with `PathNotFoundException` in `main`'s Android run 50233867868
  at `88ee160` (green on rerun; `:718-727` there). The cause — a save
  still renaming its temporary file — is a HYPOTHESIS, NOT MEASURED
  (STATE.md, entry of 14:05).
- (e) NOT MEASURED: the memory of a `Voxel` on ART (an argument from
  the declared layout); bytes per voxel after the sample-count field;
  the raw ARKit class values and their byte layout (read from the SDK
  header and Apple's documentation).
- (f) One pre-field figure is still unlabelled in a comment,
  `StructuraCapturePlugin.kt:1294` ("at ≈118 B/voxel") — a comment-only
  follow-up.
- (g) One more comment-only follow-up: the origin inference in
  `lib/capture/capture_channel.dart:369-370` still explains itself with the
  pre-v0.16.0 iPhone cloud ("iOS packs the LAST camera frame's sceneDepth").

**Compiled by CI only, nothing run on a phone.**

**Release note.** Merged through the release pull request with both
checks green. Released in v0.16.0.
