import 'dart:io';

import 'package:flutter/material.dart';

import '../capture/capture_channel.dart';
import '../capture/capture_preset.dart';
import '../model/scan.dart';
import '../storage/scan_store.dart';
import 'capture_screen.dart';
import 'capture_setup_sheet.dart';
import 'diagnostics_screen.dart';
import 'review_bundle_sheet.dart';
import 'theme.dart';
import 'viewer_screen.dart';

/// Landing screen. Queries what capture the device can do and says so honestly,
/// lists recent saved scans, and routes into a session.
class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> with WidgetsBindingObserver {
  CaptureSupport? _support;
  bool _loading = true;
  bool _geotag = false;
  List<ScanSummary>? _recent;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _check();
    _loadRecent();
    _loadGeotag();
  }

  Future<void> _loadRecent() async {
    try {
      final r = await ScanStore.list();
      if (mounted) setState(() => _recent = r);
    } catch (_) {
      if (mounted) setState(() => _recent = []);
    }
  }

  Future<void> _loadGeotag() async {
    final on = await ScanStore.geotagEnabled();
    if (mounted) setState(() => _geotag = on);
  }

  /// Toggle geotagging through the shared permission-aware flip (also used by
  /// the capture setup sheet) — two entry points, one behaviour. Enabling
  /// asks for location permission right away: a scan-time prompt would be too
  /// late to be useful.
  Future<void> _toggleGeotag() async {
    final result = await toggleGeotagSetting();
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
    });
    // A refusal also offers the shortcut to the system settings.
    ScaffoldMessenger.of(context).showSnackBar(geotagToggleSnackBar(result));
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Returning from the Play Store after an ARCore install/update — re-check.
    if (state == AppLifecycleState.resumed && _support?.canInstall == true) {
      _check();
    }
  }

  Future<void> _check() async {
    final s = await CaptureChannel.instance.querySupport();
    if (mounted) {
      setState(() {
        _support = s;
        _loading = false;
      });
    }
  }

  /// Launches the Play Store page for Google Play Services for AR. The reply
  /// fires right away; the lifecycle handler above re-checks on return.
  Future<void> _installArCore() async {
    await CaptureChannel.instance.requestArCoreInstall();
  }

  @override
  Widget build(BuildContext context) {
    final s = _support;
    return Scaffold(
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(Insets.l),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const SizedBox(height: Insets.l),
              Row(
                children: [
                  Text(
                    'Structura',
                    style: Theme.of(context).textTheme.headlineMedium?.copyWith(
                          fontWeight: FontWeight.w700,
                          letterSpacing: -0.5,
                        ),
                  ),
                  const Spacer(),
                  // Opt-in GPS geotagging for outdoor scans.
                  IconButton(
                    onPressed: _toggleGeotag,
                    tooltip: _geotag
                        ? 'Geotagging on — tap to turn off'
                        : 'Geotagging off — tap to turn on',
                    icon: Icon(
                      _geotag ? Icons.location_on : Icons.location_off_outlined,
                      color: _geotag
                          ? Theme.of(context).colorScheme.primary
                          : Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                  ),
                  // Diagnostics: device checks + staged fusion self-test.
                  IconButton(
                    onPressed: () => Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => const DiagnosticsScreen(),
                      ),
                    ),
                    tooltip: 'Diagnostics & self-test',
                    icon: Icon(
                      Icons.monitor_heart_outlined,
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: Insets.xs),
              Text(
                'Scan structures with your phone. View in 3D, clean, and export.',
                style: Theme.of(context).textTheme.bodyLarge?.copyWith(
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
              ),
              const SizedBox(height: Insets.l),
              Expanded(
                child: _loading
                    ? const Center(child: CircularProgressIndicator())
                    : SingleChildScrollView(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            _DeviceCard(
                              support: s,
                              onInstallArCore: _installArCore,
                            ),
                            ..._buildRecentScans(),
                          ],
                        ),
                      ),
              ),
              SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  onPressed: (s?.supported ?? false) ? _startCapture : null,
                  icon: const Icon(Icons.center_focus_strong),
                  label: const Text('New Scan'),
                ),
              ),
              if (!(s?.supported ?? false)) ...[
                const SizedBox(height: Insets.s),
                Text(
                  s?.reason ?? 'This device can’t do depth capture.',
                  style: TextStyle(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                    fontSize: 13,
                  ),
                ),
                const SizedBox(height: Insets.s),
                // With no depth sensor (simulator / non-Pro / desktop), you can
                // still run the FULL pipeline on a realistic simulated scan —
                // honestly labelled, so the app is demonstrable everywhere.
                SizedBox(
                  width: double.infinity,
                  child: OutlinedButton.icon(
                    onPressed: _startSimulatedCapture,
                    icon: const Icon(Icons.view_in_ar_outlined),
                    label: const Text('Try a simulated scan'),
                  ),
                ),
              ],
              const SizedBox(height: Insets.m),
            ],
          ),
        ),
      ),
    );
  }

  /// Recent saved scans — tap to open, long-press for actions. Empty until the
  /// first scan is auto-saved.
  List<Widget> _buildRecentScans() {
    final recent = _recent;
    if (recent == null || recent.isEmpty) return const [];
    return [
      const SizedBox(height: Insets.m),
      Text(
        'Recent scans',
        style: Theme.of(context)
            .textTheme
            .titleMedium
            ?.copyWith(fontWeight: FontWeight.w600),
      ),
      const SizedBox(height: Insets.s),
      GridView.builder(
        shrinkWrap: true,
        physics: const NeverScrollableScrollPhysics(),
        gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: 2,
          mainAxisSpacing: Insets.s,
          crossAxisSpacing: Insets.s,
          childAspectRatio: 0.82,
        ),
        itemCount: recent.length,
        itemBuilder: (context, i) => _ScanTile(
          summary: recent[i],
          onOpen: () => _openScan(recent[i]),
          onRename: () => _renameScan(recent[i]),
          onDelete: () => _deleteScan(recent[i]),
          onExportBundle: () => _exportBundle(recent[i]),
        ),
      ),
    ];
  }

  Future<void> _openScan(ScanSummary summary) async {
    try {
      final scan = await ScanStore.load(summary.id);
      if (!mounted) return;
      await Navigator.of(context).push(
        MaterialPageRoute(builder: (_) => ViewerScreen(scan: scan)),
      );
      await _loadRecent(); // name/edit changes from the viewer
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Could not open scan: $e')),
        );
      }
    }
  }

  /// Card action "Export review bundle": the card only holds a [ScanSummary],
  /// so load the full scan first, then run the shared export flow (sheet →
  /// build → native folder picker → snackbar) — the same one the review
  /// screen's toolbar uses.
  Future<void> _exportBundle(ScanSummary summary) async {
    final Scan scan;
    try {
      scan = await ScanStore.load(summary.id);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Could not open scan: $e')),
        );
      }
      return;
    }
    if (!mounted) return;
    await runReviewBundleExport(context, scan);
  }

  Future<void> _renameScan(ScanSummary summary) async {
    final controller = TextEditingController(text: summary.name);
    final name = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Rename scan'),
        content: TextField(
          controller: controller,
          autofocus: true,
          maxLength: 60,
          onSubmitted: (v) => Navigator.of(context).pop(v),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(controller.text),
            child: const Text('Rename'),
          ),
        ],
      ),
    );
    if (name == null || name.trim().isEmpty || name.trim() == summary.name) {
      return;
    }
    await ScanStore.rename(summary.id, name.trim());
    await _loadRecent();
  }

  Future<void> _deleteScan(ScanSummary summary) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Delete scan?'),
        content: Text('"${summary.name}" and its files will be removed from '
            'this device. This cannot be undone.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: const Color(0xFFB3564C),
            ),
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    await ScanStore.delete(summary.id);
    await _loadRecent();
  }

  /// Opens the pre-capture setup sheet (mode, capability, geotag, recording),
  /// then starts a real capture with the chosen preset. A dismissed sheet pops
  /// null — no capture starts at all. A "Scan Again" review outcome loops the
  /// flow so the sheet reopens immediately for the next capture.
  Future<void> _startCapture() => _runCaptureFlow(simulated: false);

  /// Same setup-sheet flow, then the simulated (sensorless) capture path —
  /// honestly labelled, demonstrable on devices without a depth sensor.
  Future<void> _startSimulatedCapture() => _runCaptureFlow(simulated: true);

  /// One capture round: setup sheet → capture screen. A "Scan Again" review
  /// outcome loops straight back to the sheet — the same real or simulated
  /// path as the original entry, so the `simulate` flag stays as this entry
  /// last set it.
  Future<void> _runCaptureFlow({required bool simulated}) async {
    var again = true;
    while (again) {
      again = false;
      if (!mounted) return;
      CaptureChannel.instance.simulate = simulated;
      final CapturePreset? preset = await CaptureSetupSheet.show(context);
      if (!mounted || preset == null) return;
      final CaptureScreenResult? result = await Navigator.of(context).push(
        MaterialPageRoute<CaptureScreenResult>(
          builder: (_) => CaptureScreen(preset: preset),
        ),
      );
      _loadRecent(); // new auto-saved scan appears
      if (result == CaptureScreenResult.scanAgain && mounted) {
        again = true; // "Scan Again" — straight back to setup
      }
    }
  }
}

/// One action on a scan card. ONE list ([_ScanTile._cardActions]) feeds BOTH
/// the long-press sheet and the visible overflow menu, so the two entry
/// points can never drift apart.
class _ScanCardAction {
  const _ScanCardAction(this.label, this.icon, this.onTap);

  final String label;
  final IconData icon;
  final VoidCallback onTap;
}

/// One recent scan in the home grid: thumbnail, name, date + counts, geo mark.
class _ScanTile extends StatelessWidget {
  const _ScanTile({
    required this.summary,
    required this.onOpen,
    required this.onRename,
    required this.onDelete,
    required this.onExportBundle,
  });

  final ScanSummary summary;
  final VoidCallback onOpen;
  final VoidCallback onRename;
  final VoidCallback onDelete;
  final VoidCallback onExportBundle;

  /// The single source of truth for card actions.
  List<_ScanCardAction> get _cardActions => [
        _ScanCardAction('Open', Icons.open_in_new, onOpen),
        _ScanCardAction('Rename', Icons.edit, onRename),
        _ScanCardAction(
          'Export review bundle',
          Icons.ios_share,
          onExportBundle,
        ),
        _ScanCardAction('Delete', Icons.delete_outline, onDelete),
      ];

  @override
  Widget build(BuildContext context) {
    final thumb = summary.thumbPath != null
        ? Image.file(
            File(summary.thumbPath!),
            fit: BoxFit.cover,
            errorBuilder: (_, __, ___) => _placeholder(context),
          )
        : _placeholder(context);
    return Card(
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onOpen,
        onLongPress: () => _showActionSheet(context),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(child: thumb),
            Padding(
              padding: const EdgeInsets.all(Insets.s),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          summary.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      // Visible affordance for the same actions long-press
                      // offers — discoverable without knowing the gesture.
                      _overflowMenu(context),
                    ],
                  ),
                  const SizedBox(height: 2),
                  Text(
                    '${summary.pointCount == 0 ? '${summary.triangleCount} tris' : '${_k(summary.pointCount)} pts'}'
                    ' · ${summary.createdAt.month}/${summary.createdAt.day}'
                    '${summary.hasGeo ? ' · 📍' : ''}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                      fontSize: 11,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// The overflow menu, built from the SAME action list as the long-press
  /// sheet. Themed via the color scheme so it is visible on light and dark.
  Widget _overflowMenu(BuildContext context) {
    final actions = _cardActions;
    return PopupMenuButton<_ScanCardAction>(
      tooltip: 'Scan actions',
      icon: Icon(
        Icons.more_vert,
        size: 20,
        color: Theme.of(context).colorScheme.onSurfaceVariant,
      ),
      itemBuilder: (context) => [
        for (final action in actions)
          PopupMenuItem(
            value: action,
            child: Row(
              children: [
                Icon(action.icon, size: 20),
                const SizedBox(width: 12),
                // Expanded so a long label wraps instead of overflowing.
                Expanded(child: Text(action.label)),
              ],
            ),
          ),
      ],
      onSelected: (action) => action.onTap(),
    );
  }

  static String _k(int n) =>
      n >= 1000 ? '${(n / 1000).toStringAsFixed(1)}k' : '$n';

  Widget _placeholder(BuildContext context) => Container(
        color: Theme.of(context).colorScheme.surfaceContainerHighest,
        child: Center(
          child: Icon(
            Icons.view_in_ar_outlined,
            color: Theme.of(context)
                .colorScheme
                .onSurfaceVariant
                .withValues(alpha: 0.4),
            size: 34,
          ),
        ),
      );

  /// Long-press actions sheet, built from the SAME list as the overflow menu.
  Future<void> _showActionSheet(BuildContext context) async {
    await showModalBottomSheet(
      context: context,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final action in _cardActions)
              ListTile(
                leading: Icon(action.icon),
                title: Text(action.label),
                onTap: () {
                  Navigator.of(context).pop();
                  action.onTap();
                },
              ),
          ],
        ),
      ),
    );
  }
}

/// Honestly reports the capture quality the device supports — never dresses up a
/// depth-from-motion phone as LiDAR.
class _DeviceCard extends StatelessWidget {
  const _DeviceCard({required this.support, this.onInstallArCore});
  final CaptureSupport? support;
  final Future<void> Function()? onInstallArCore;

  @override
  Widget build(BuildContext context) {
    final q = support?.quality ?? CaptureQuality.unknown;
    final ok = support?.supported ?? false;
    final colors = Theme.of(context).colorScheme;
    final (icon, tint, title, sub) = switch (q) {
      CaptureQuality.lidar => (
          Icons.sensors,
          colors.primary,
          'LiDAR ready',
          'Dedicated depth sensor — cleanest scans.'
        ),
      CaptureQuality.depthFromMotion => (
          Icons.motion_photos_on,
          colors.secondary,
          'Depth (motion)',
          'No ToF sensor — works, but noisier. Move slowly for best results.'
        ),
      CaptureQuality.unknown => (
          Icons.help_outline,
          colors.onSurfaceVariant,
          ok ? 'Depth capture' : 'No depth capture',
          // The real diagnosis from the platform plugin, not a generic guess.
          ok
              ? 'Ready to scan.'
              : support?.reason ?? 'This device lacks a supported depth API.'
        ),
    };
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(Insets.m),
        child: Row(
          children: [
            Icon(icon, color: tint, size: 34),
            const SizedBox(width: Insets.m),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: const TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    sub,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                      fontSize: 13,
                    ),
                  ),
                  // A blocker the user can fix right here: missing/outdated ARCore.
                  if (!ok &&
                      (support?.canInstall ?? false) &&
                      onInstallArCore != null) ...[
                    const SizedBox(height: Insets.xs),
                    Align(
                      alignment: Alignment.centerRight,
                      child: TextButton.icon(
                        onPressed: onInstallArCore,
                        icon: const Icon(Icons.download_outlined, size: 18),
                        label: const Text('Install / update ARCore'),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
