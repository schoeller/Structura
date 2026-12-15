import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:flutter/material.dart';

import '../capture/capture_channel.dart';
import '../capture/capture_preset.dart';
import '../model/scan.dart';
import '../storage/scan_store.dart';
import 'theme.dart';

/// What the shared geotag flip decided, so both entry points (the home
/// app-bar button and [CaptureSetupSheet]) can say exactly what happened.
enum GeotagToggleResult { enabled, disabled, permissionDenied }

/// The ONE permission-aware geotag toggle, shared by the home app-bar button
/// and the capture setup sheet — two entry points, one behaviour, no drift.
///
/// Enabling asks for location permission right away: a scan-time prompt would
/// be too late to be useful. Denying keeps geotagging off, honestly.
/// [requestLocationPermission] is injectable so tests can fake the OS prompt;
/// production goes through [CaptureChannel.requestLocationAccess] (the app's
/// own native request on iOS, permission_handler elsewhere), and a platform
/// with nothing answering also keeps geotagging off instead of faking
/// success.
Future<GeotagToggleResult> toggleGeotagSetting({
  Future<bool> Function()? requestLocationPermission,
}) async {
  final enabled = !(await ScanStore.geotagEnabled());
  if (enabled) {
    final granted = requestLocationPermission != null
        ? await requestLocationPermission()
        : await CaptureChannel.instance.requestLocationAccess();
    if (!granted) return GeotagToggleResult.permissionDenied;
  }
  await ScanStore.setGeotagEnabled(enabled);
  return enabled ? GeotagToggleResult.enabled : GeotagToggleResult.disabled;
}

/// How long a refusal stays on screen: the message names a Settings path the
/// user has to read and follow, which the default 4 s does not allow.
const Duration accessDeniedSnackBarDuration = Duration(seconds: 10);

/// The "Open Settings" action on a refusal snackbar: a shortcut to where the
/// access can be granted, so the user needn't find the path by hand.
SnackBarAction openSettingsSnackBarAction(CaptureChannel channel) =>
    SnackBarAction(
      label: openSettingsActionLabel,
      onPressed: () => channel.openAppSettings(),
    );

/// The one line each toggle outcome surfaces to the user. A refusal names
/// where location access can be allowed ([locationAccessDeniedMessage]).
String geotagToggleMessage(GeotagToggleResult result) => switch (result) {
      GeotagToggleResult.enabled =>
        'Geotagging on — new scans store GPS position.',
      GeotagToggleResult.disabled => 'Geotagging off.',
      GeotagToggleResult.permissionDenied => locationAccessDeniedMessage(),
    };

/// The snackbar for a toggle outcome. A refusal additionally carries the
/// "Open Settings" action and stays longer.
SnackBar geotagToggleSnackBar(
  GeotagToggleResult result, {
  CaptureChannel? channel,
}) {
  final refused = result == GeotagToggleResult.permissionDenied;
  return SnackBar(
    content: Text(geotagToggleMessage(result)),
    duration: refused
        ? accessDeniedSnackBarDuration
        : const Duration(milliseconds: 4000),
    action: refused
        ? openSettingsSnackBarAction(channel ?? CaptureChannel.instance)
        : null,
  );
}

/// The capture settings the native side ACTUALLY applies per mode — the same
/// numbers the chooser in `capture_screen.dart` surfaces ("30 mm voxels · up
/// to 12 m"). Keep in sync with the native defaults; never invent values here.
/// Outdoor deliberately reuses Room's 12 m maximum: ARCore depth-from-motion
/// has no longer honest reach, so nothing here promises one.
String captureModeDetails(CaptureMode mode) => switch (mode) {
      CaptureMode.room => 'Walls, floors, corners · 30 mm voxels · up to 12 m',
      CaptureMode.object => 'Small objects · 5 mm voxels · up to 2.5 m',
      CaptureMode.outdoor =>
        'Roads, buildings, bridges, pits, sheet-pile walls · '
            '50 mm voxels · up to 12 m',
    };

/// The honest one-line caveat shown when Outdoor is selected: coarse voxels,
/// and depth from motion is range-limited, so distant surfaces are
/// approximate. Never shown for Room/Object — their ranges really do match
/// the hardware.
const String captureOutdoorCaveat =
    'Large outdoor structures are captured at reduced detail. Depth from '
    'motion has a limited range, so distant surfaces are approximate.';

/// The non-blocking nudge shown beside the geotag switch when Outdoor is
/// selected and geotagging is off: an outdoor scan is one of the few scans
/// where WHERE matters as much as WHAT. The existing permission-aware toggle
/// handles everything — no extra prompt here.
const String captureOutdoorGeotagHint =
    'Tip: turn on geotagging to record where an outdoor scan was taken.';

/// The opt-in experimental flatter-walls switch, shown ONLY while Room is
/// selected on Android: title and honest caveat. ON asks the native scan
/// engine to integrate with the slower VOXEL_CENTER TSDF strategy instead of
/// the default RAY_BAND — straighter walls at a higher per-frame cost, so it
/// may drop frames on slower phones. Default OFF; default captures are
/// byte-identical to before.
const String captureFlatWallsTitle = 'Flatter walls (experimental)';
const String captureFlatWallsSubtitle =
    'Uses a slower scan-engine method that gives straighter walls. May drop '
    'frames on slower phones.';

/// The Android far-depth distance weight switch (DECISIONS.md R32), shown on
/// Android in EVERY mode: the weight discounts depth beyond 4 m in the
/// Android fusion, so it is not bound to one mode. Default ON — the native
/// default; OFF is the exact pre-weight integration (every pixel at full
/// weight). NOT validated on a device. The choice is never reset when the
/// mode changes, and ON sends nothing on the start call, so captures made
/// with the default keep the exact wire format of before.
const String captureDistanceWeightTitle = 'Less weight for depth beyond 4 m';
const String captureDistanceWeightSubtitle =
    'On by default. Off counts every pixel at full weight, as in earlier '
    'versions. Not validated on a device.';

/// The opt-in experimental live object fitting switch (Phase 2), shown ONLY
/// while Room is selected on Android or iOS — the two platforms whose native
/// capture views embed the same `structura/ar_view` surface and stream the
/// same live event keys. ON makes the native side stream decimated point
/// snapshots ~1 Hz and Dart refit plane objects live, so the HUD can judge
/// whether more scanning is needed while the scan runs. Default OFF; default
/// captures are byte-identical to before.
const String captureLiveVectorizeTitle = 'Live object fitting (experimental)';
const String captureLiveVectorizeSubtitle =
    'Fits planes while you scan and tells you what is still missing. Uses '
    'extra processing.';

/// The opt-in colour-neutralisation switch: title states plainly that the
/// result is an ESTIMATE. OFF (the default) keeps saved colours exactly as
/// the camera saw them; ON cancels the measured warm cast in the SAVED
/// mesh's colours at processing time (see lib/mesh/colour_neutralise.dart).
/// It lives in the sheet's expandable "<mode> settings" section (shown for
/// every mode — the setting is per app), so the sheet's default layout and
/// every mode's quick path stay exactly as they were.
const String captureColourNeutralTitle = 'Neutralise colours (estimate)';
const String captureColourNeutralSubtitle =
    'Cancels the measured warm light cast in the saved scan\'s colours. '
    'This is an estimate — it assumes a typical surface in the room is '
    'neutral. Off by default: colours stay as the camera saw them. The '
    'live view is not affected.';

/// The honest capability line from the SAME source as the home screen's device
/// card: what `querySupport()` measured, never a dressed-up claim.
String captureCapabilityLabel(CaptureQuality quality) => switch (quality) {
      CaptureQuality.lidar => 'LiDAR',
      CaptureQuality.depthFromMotion =>
        'Depth from motion — approximate geometry',
      CaptureQuality.unknown => 'Capability unknown',
    };

/// The one technique tip before a scan: smooth TRANSLATION beats pivoting in
/// place — the tracker needs to see surfaces from several angles.
const String captureTechniqueTip =
    'Move slowly sideways so the phone can see surfaces from several angles.';

/// Sheet content padding: roomy top, roomier bottom above the home indicator.
const _sheetPad = EdgeInsets.fromLTRB(Insets.l, Insets.m, Insets.l, Insets.l);

/// Pre-capture setup, opened from "New Scan": Room / Object / Outdoor, the
/// honest capability line, geotagging, and the opt-in frame recording —
/// everything worth deciding BEFORE capture starts. Resolves with a
/// [CapturePreset] for `CaptureScreen`; null means the user closed it and
/// nothing starts.
class CaptureSetupSheet extends StatefulWidget {
  const CaptureSetupSheet({
    super.key,
    this.querySupport,
    this.toggleGeotag,
    this.toggleColourNeutral,
  });

  /// Overridable for tests: where the capability answer comes from. Defaults
  /// to the real [CaptureChannel.instance.querySupport].
  final Future<CaptureSupport> Function()? querySupport;

  /// Overridable for tests: performs the permission-aware toggle. Defaults to
  /// the shared [toggleGeotagSetting].
  final Future<GeotagToggleResult> Function()? toggleGeotag;

  /// Overridable for tests: persists the per-app colour-neutralisation
  /// choice. Defaults to the real [ScanStore.setColourNeutraliseEnabled].
  final Future<void> Function(bool)? toggleColourNeutral;

  /// Opens the sheet over [context] and resolves with the chosen preset, or
  /// null when dismissed.
  static Future<CapturePreset?> show(BuildContext context) =>
      showModalBottomSheet<CapturePreset>(
        context: context,
        isScrollControlled: true,
        builder: (_) => const CaptureSetupSheet(),
      );

  @override
  State<CaptureSetupSheet> createState() => _CaptureSetupSheetState();
}

class _CaptureSetupSheetState extends State<CaptureSetupSheet> {
  CaptureMode _mode = CaptureMode.room;
  bool _record = false;
  bool _flatWalls = false;
  bool _liveVectorize = false;

  /// The Android far-depth distance weight: default ON (the native default,
  /// so a capture made without touching the switch is unchanged). Not reset
  /// when the mode changes — the weight applies to every Android capture.
  bool _distanceWeight = true;

  /// Per-app stored (ScanStore settings) colour-neutralisation estimate —
  /// default OFF; only new scans captured while it is on are corrected.
  bool _colourNeutral = false;
  bool _detailsOpen = false;
  bool _geotag = false;

  /// Set when the last attempt to switch geotagging ON was refused for
  /// missing location access: the sheet then shows the explanation — and
  /// the Settings shortcut — inline under the switch. A snackbar would land
  /// on the Scaffold BEHIND this sheet, where the sheet covers it.
  bool _geotagDenied = false;

  bool _loadingSupport = true;

  /// Set when the capability query itself failed — shown as "Capability
  /// unknown", never guessed around.
  bool _supportFailed = false;
  CaptureSupport? _support;

  @override
  void initState() {
    super.initState();
    _loadSupport();
    _loadGeotag();
    _loadColourNeutral();
  }

  Future<void> _loadSupport() async {
    try {
      final s =
          await (widget.querySupport ?? CaptureChannel.instance.querySupport)();
      if (mounted) {
        setState(() {
          _support = s;
          _loadingSupport = false;
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _supportFailed = true;
          _loadingSupport = false;
        });
      }
    }
  }

  Future<void> _loadGeotag() async {
    final on = await ScanStore.geotagEnabled();
    if (mounted) setState(() => _geotag = on);
  }

  /// The colour-neutralisation estimate is a per-app setting (like geotagging):
  /// what the sheet shows is what new scans will do.
  Future<void> _loadColourNeutral() async {
    final on = await ScanStore.colourNeutraliseEnabled();
    if (mounted) setState(() => _colourNeutral = on);
  }

  Future<void> _toggleGeotag() async {
    final result = await (widget.toggleGeotag ?? toggleGeotagSetting)();
    if (!mounted) return;
    setState(() {
      switch (result) {
        case GeotagToggleResult.enabled:
          _geotag = true;
        case GeotagToggleResult.disabled:
          _geotag = false;
        case GeotagToggleResult.permissionDenied:
          break; // stays off, honestly
      }
      _geotagDenied = result == GeotagToggleResult.permissionDenied;
    });
    if (_geotagDenied) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(geotagToggleMessage(result))),
    );
  }

  String get _capabilityText {
    if (_loadingSupport) return 'Checking this device…';
    final s = _support;
    if (!_supportFailed && s != null) return captureCapabilityLabel(s.quality);
    return 'Capability unknown';
  }

  /// The flatter-walls switch is an Android scan-engine strategy — the
  /// control exists only there (never web, never iOS where the engine is a
  /// different native implementation).
  bool get _flatWallsAvailable =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  /// The far-depth weight lives in the ANDROID fusion (DECISIONS.md R32) —
  /// the switch exists only there, and only for Room and Outdoor (never
  /// web, never iOS, never Object). Same platform rule as the
  /// flatter-walls switch; unlike it, the choice is never reset when the
  /// mode changes.
  bool get _distanceWeightAvailable =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  /// The live-fitting switch is available wherever the native side streams
  /// the live snapshot keys the fit consumes (`liveSeq`, `livePoints`, …):
  /// Android AND iOS embed the same `structura/ar_view` view type with the
  /// same event contract. No other platform (web, desktop) gets it.
  bool get _liveFittingAvailable =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS);

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    // Capability icon + tint follow the same quality mapping as the home
    // device card, but through the theme so a light theme stays legible.
    final (capIcon, capTint) = switch (_support?.quality) {
      CaptureQuality.lidar => (Icons.sensors, cs.primary),
      CaptureQuality.depthFromMotion => (Icons.motion_photos_on, cs.secondary),
      _ => (Icons.help_outline, cs.onSurfaceVariant),
    };

    return SafeArea(
      child: ConstrainedBox(
        // Tall content (big text, small screens) scrolls instead of clipping.
        constraints: BoxConstraints(
          maxHeight: MediaQuery.of(context).size.height * 0.85,
        ),
        child: SingleChildScrollView(
          child: Padding(
            padding: _sheetPad,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        'New scan',
                        style: tt.titleLarge
                            ?.copyWith(fontWeight: FontWeight.w700),
                      ),
                    ),
                    // Close affordance: pops null — no capture starts.
                    IconButton(
                      onPressed: () => Navigator.of(context).pop(),
                      tooltip: 'Close',
                      icon: const Icon(Icons.close),
                    ),
                  ],
                ),
                const SizedBox(height: Insets.xs),

                // a. Room / Object / Outdoor — an explicit decision before
                // capture. A Wrap of choice chips, not a three-segment
                // SegmentedButton: at 360 dp with 1.6× text scale three
                // segments cannot share one row, and a SegmentedButton is a
                // Row that clips instead of wrapping. Chips degrade to a
                // second line gracefully; exactly-one-selected stays.
                Text('What are you scanning?', style: tt.titleSmall),
                const SizedBox(height: Insets.xs),
                Semantics(
                  label: 'Scan type: Room, Object or Outdoor',
                  child: Wrap(
                    spacing: Insets.s,
                    runSpacing: Insets.xs,
                    children: [
                      for (final mode in CaptureMode.values)
                        ChoiceChip(
                          label: Text(captureModeLabel(mode)),
                          selected: _mode == mode,
                          onSelected: (_) => setState(() {
                            _mode = mode;
                            // The flatter-walls and live-fitting switches
                            // are Room-only: leaving Room resets both, so a
                            // stale opt-in can never ride into an
                            // Object/Outdoor scan. The far-depth weight is
                            // deliberately NOT reset: it is not bound to a
                            // mode (see its tile below).
                            if (mode != CaptureMode.room) {
                              _flatWalls = false;
                              _liveVectorize = false;
                            }
                          }),
                          avatar: Icon(
                            switch (mode) {
                              CaptureMode.room => Icons.meeting_room_outlined,
                              CaptureMode.object => Icons.category_outlined,
                              CaptureMode.outdoor => Icons.foundation_outlined,
                            },
                            size: 18,
                          ),
                        ),
                    ],
                  ),
                ),

                // Optional expandable details: the real per-mode settings.
                InkWell(
                  onTap: () => setState(() => _detailsOpen = !_detailsOpen),
                  child: Semantics(
                    button: true,
                    label: _detailsOpen
                        ? 'Hide ${_mode.name} capture settings'
                        : 'Show ${_mode.name} capture settings',
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: Insets.xs),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            _detailsOpen
                                ? Icons.expand_less
                                : Icons.expand_more,
                            size: 18,
                            color: cs.onSurfaceVariant,
                          ),
                          const SizedBox(width: 4),
                          // Flexible, not bare: "Outdoor settings" at large
                          // text scales is wider than a 360 dp sheet, and a
                          // min-size Row renders text at intrinsic width —
                          // overflow. The label may wrap; the toggle must not.
                          Flexible(
                            child: Text(
                              '${captureModeLabel(_mode)} settings',
                              style: tt.bodySmall
                                  ?.copyWith(color: cs.onSurfaceVariant),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
                // AnimatedSize (not AnimatedCrossFade): the collapsed content
                // is REMOVED from the tree, not just faded out, so the sheet
                // stays honest for finders, screen order, and hit testing.
                AnimatedSize(
                  duration: const Duration(milliseconds: 150),
                  alignment: Alignment.topLeft,
                  child: _detailsOpen
                      ? Align(
                          alignment: Alignment.centerLeft,
                          child: Padding(
                            padding: const EdgeInsets.only(bottom: Insets.xs),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  captureModeDetails(_mode),
                                  style: tt.bodySmall
                                      ?.copyWith(color: cs.onSurfaceVariant),
                                ),
                                // e1. The opt-in ESTIMATED colour
                                // neutralisation lives in this expander — the
                                // sheet's "more settings" place — stored per
                                // app, so it applies to every new scan while
                                // it is on, in every mode. Default OFF.
                                SwitchListTile(
                                  value: _colourNeutral,
                                  onChanged: (v) async {
                                    setState(() => _colourNeutral = v);
                                    await (widget.toggleColourNeutral ??
                                            ScanStore
                                                .setColourNeutraliseEnabled)(
                                        v,
                                      );
                                  },
                                  contentPadding: EdgeInsets.zero,
                                  secondary: const Icon(Icons.palette_outlined),
                                  title:
                                      const Text(captureColourNeutralTitle),
                                  subtitle: Text(
                                    captureColourNeutralSubtitle,
                                    style: TextStyle(
                                      color: cs.onSurfaceVariant,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        )
                      : const SizedBox(width: double.infinity),
                ),

                // HonestOutdoor caveat, only while Outdoor is selected: the
                // coarsest setting and the depth-from-motion range limit mean
                // distant surfaces are approximate. Room/Object need no such
                // line — their numbers match what the hardware delivers.
                if (_mode == CaptureMode.outdoor)
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(
                        Icons.warning_amber_outlined,
                        size: 18,
                        color: cs.onSurfaceVariant,
                      ),
                      const SizedBox(width: Insets.xs),
                      Expanded(
                        child: Text(
                          captureOutdoorCaveat,
                          style: tt.bodySmall
                              ?.copyWith(color: cs.onSurfaceVariant),
                        ),
                      ),
                    ],
                  ),
                const SizedBox(height: Insets.xs),

                // b. Honest capability, straight from querySupport().
                Row(
                  children: [
                    Icon(capIcon, size: 18, color: capTint),
                    const SizedBox(width: Insets.xs),
                    Expanded(
                      child: Text(
                        _capabilityText,
                        style:
                            tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: Insets.xs),

                // c. Geotagging — the shared permission-aware toggle.
                // Outdoor adds a non-blocking nudge beside it (while
                // geotagging is OFF): where an outdoor scan was taken is
                // usually the point. The toggle below stays the ONE control;
                // this row never requests a permission itself.
                if (_mode == CaptureMode.outdoor && !_geotag)
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(
                        Icons.location_on_outlined,
                        size: 18,
                        color: cs.onSurfaceVariant,
                      ),
                      const SizedBox(width: Insets.xs),
                      Expanded(
                        child: Text(
                          captureOutdoorGeotagHint,
                          style: tt.bodySmall
                              ?.copyWith(color: cs.onSurfaceVariant),
                        ),
                      ),
                    ],
                  ),
                SwitchListTile(
                  value: _geotag,
                  onChanged: (_) => _toggleGeotag(),
                  contentPadding: EdgeInsets.zero,
                  secondary: Icon(
                    _geotag ? Icons.location_on : Icons.location_off_outlined,
                  ),
                  title: Text(_geotag ? 'Geotagging on' : 'Geotagging off'),
                  subtitle: Text(
                    'Store GPS position with new scans',
                    style: TextStyle(color: cs.onSurfaceVariant),
                  ),
                ),
                // Location access was refused: explain, right beside the
                // switch that stayed off, with the Settings shortcut.
                if (_geotagDenied) const _LocationDeniedNotice(),

                // d. One technique tip: translation, not pivoting.
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(
                      Icons.tips_and_updates_outlined,
                      size: 18,
                      color: cs.onSurfaceVariant,
                    ),
                    const SizedBox(width: Insets.xs),
                    Expanded(
                      child: Text(
                        captureTechniqueTip,
                        style:
                            tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: Insets.xs),

                // e. Opt-in frame recording (STR1), default off.
                SwitchListTile(
                  value: _record,
                  onChanged: (v) => setState(() => _record = v),
                  contentPadding: EdgeInsets.zero,
                  secondary: const Icon(Icons.fiber_manual_record_outlined),
                  title: const Text('Record frames'),
                  subtitle: Text(
                    'Opt-in. Saves the exact frames the fusion integrates, so '
                    'a bad scan can be replayed and analyzed offline.',
                    style: TextStyle(color: cs.onSurfaceVariant),
                  ),
                ),

                // e2. Opt-in experimental flatter-walls integration — ONLY
                // while Room is selected on Android: it switches the native
                // scan engine to the slower VOXEL_CENTER strategy, which is
                // meaningless (and unavailable) for other modes/platforms.
                // Default OFF; leaving Room resets it (see the chips above).
                if (_mode == CaptureMode.room && _flatWallsAvailable)
                  SwitchListTile(
                    value: _flatWalls,
                    onChanged: (v) => setState(() => _flatWalls = v),
                    contentPadding: EdgeInsets.zero,
                    secondary: const Icon(Icons.straighten_outlined),
                    title: const Text(captureFlatWallsTitle),
                    subtitle: Text(
                      captureFlatWallsSubtitle,
                      style: TextStyle(color: cs.onSurfaceVariant),
                    ),
                  ),

                // e2b. The Android far-depth weight — Room and Outdoor on
                // Android, and never reset by a mode change (the weight
                // discounts depth beyond 4 m in the Android fusion).
                // Hidden for Object: that preset caps depth at 2.5 m and
                // the weight band starts at 4 m, so the switch can change
                // nothing in an Object scan (the choice made in Room is
                // kept while the user looks at Object and comes back).
                // Default ON; ON sends nothing on the start call (the
                // exact wire of every earlier capture), OFF sends
                // distanceWeight: false.
                if (_distanceWeightAvailable && _mode != CaptureMode.object)
                  SwitchListTile(
                    value: _distanceWeight,
                    onChanged: (v) => setState(() => _distanceWeight = v),
                    contentPadding: EdgeInsets.zero,
                    secondary: const Icon(Icons.line_weight),
                    title: const Text(captureDistanceWeightTitle),
                    subtitle: Text(
                      captureDistanceWeightSubtitle,
                      style: TextStyle(color: cs.onSurfaceVariant),
                    ),
                  ),

                // e3. Opt-in experimental live object fitting (Phase 2) —
                // ONLY while Room is selected on Android or iOS: both native
                // capture views stream the live point snapshots the fit
                // consumes, and the judgement targets room scans. (The
                // flatter-walls switch above stays Android-only — it selects
                // an Android scan-engine mode.) Default OFF; leaving Room
                // resets it (see the chips above).
                if (_mode == CaptureMode.room && _liveFittingAvailable)
                  SwitchListTile(
                    value: _liveVectorize,
                    onChanged: (v) => setState(() => _liveVectorize = v),
                    contentPadding: EdgeInsets.zero,
                    secondary: const Icon(Icons.view_in_ar_outlined),
                    title: const Text(captureLiveVectorizeTitle),
                    subtitle: Text(
                      captureLiveVectorizeSubtitle,
                      style: TextStyle(color: cs.onSurfaceVariant),
                    ),
                  ),
                const SizedBox(height: Insets.m),

                // f. Start — pops the preset; close/dismiss pops null.
                FilledButton.icon(
                  onPressed: () => Navigator.of(context).pop(
                    CapturePreset(
                      mode: _mode,
                      record: _record,
                      flatWalls: _flatWalls,
                      liveVectorize: _liveVectorize,
                      distanceWeight: _distanceWeight,
                    ),
                  ),
                  icon: const Icon(Icons.view_in_ar_outlined),
                  label: const Text('Start Scan'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// The sheet's explanation when switching geotagging ON was refused for
/// missing location access: the message (from one shared place, naming the
/// Settings path of this platform) and a button that opens those settings.
///
/// Shown inline under the geotag switch on purpose. The sheet has no
/// Scaffold of its own, so a snackbar from here would be drawn by the page
/// BEHIND the sheet — which covers the bottom of the screen it lands on, so
/// the user would never read it.
class _LocationDeniedNotice extends StatelessWidget {
  const _LocationDeniedNotice();

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    return Padding(
      padding: const EdgeInsets.only(left: Insets.m, bottom: Insets.s),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            Icons.location_off_outlined,
            size: 18,
            color: cs.onSurfaceVariant,
          ),
          const SizedBox(width: Insets.xs),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  locationAccessDeniedMessage(),
                  style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                ),
                TextButton.icon(
                  onPressed: () => CaptureChannel.instance.openAppSettings(),
                  icon: const Icon(Icons.settings_outlined, size: 18),
                  label: const Text(openSettingsActionLabel),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
