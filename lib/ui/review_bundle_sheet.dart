import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../model/scan.dart';
import '../review/review_bundle.dart';
import 'theme.dart';
import 'viewer_screen.dart';

/// What [ReviewBundleSheet] collected before it closed: the user's optional
/// notes and whether the scan's GPS position may go into the bundle. The zip
/// itself is built later by `buildReviewBundle` (review_bundle.dart) — this
/// file only gathers input and runs the shared export flow.
class ReviewBundleDraft {
  const ReviewBundleDraft({required this.notes, required this.includeLocation});

  /// Free-text context the user adds for whoever reviews the bundle.
  final String notes;

  /// Whether the scan's WGS84 position may be embedded — only offered at all
  /// when the scan actually carries a geotag.
  final bool includeLocation;
}

/// The whole export flow, shared by the review screen's toolbar action and the
/// home scan-card action, so the two entry points cannot drift: open the
/// [ReviewBundleSheet], gather app info (best-effort), build the zip in the
/// same isolate, hand it to the native folder picker, and report the outcome
/// in a snackbar — "Saved <file> to <folder>", "Export cancelled" (picker
/// dismissed), or "Could not export: …". [onBusy] brackets the build+picker
/// phase (the review screen swaps its toolbar icon for a progress spinner).
///
/// Resolves with the snackbar message, or null when the sheet was dismissed
/// without a draft (nothing happened, so nothing is reported). Every failure
/// path is caught — the caller is never left waiting and never crashed.
Future<String?> runReviewBundleExport(
  BuildContext context,
  Scan scan, {
  void Function(bool running)? onBusy,
}) async {
  final draft = await ReviewBundleSheet.show(context, scan: scan);
  if (draft == null || !context.mounted) return null;

  onBusy?.call(true);
  try {
    // Best-effort: app version etc. for the diagnostics sidecar. A platform
    // without the native implementation (or a failing query) just exports
    // without it. Bounded: a wedged native appInfo call must not hold the
    // export spinner forever — after 5 s the bundle exports without it.
    Map<String, String> appInfo = const {};
    try {
      appInfo = await ReviewBundleExporter.appInfo().timeout(
        const Duration(seconds: 5),
        onTimeout: () => <String, String>{},
      );
    } catch (_) {
      appInfo = const {};
    }
    if (!context.mounted) return null;

    final bytes = await buildReviewBundle(
      ReviewBundleRequest(
        scan: scan,
        notes: draft.notes,
        includeLocation: draft.includeLocation,
        appInfo: appInfo,
      ),
    );
    if (!context.mounted) return null;

    final result = await ReviewBundleExporter.export(
      bytes: bytes,
      suggestedName: reviewBundleFileName(scan),
    );
    if (!context.mounted) return null;

    final message = result == null
        ? 'Export cancelled'
        : 'Saved ${result['fileName'] ?? reviewBundleFileName(scan)} '
            'to ${result['folderName'] ?? 'the chosen folder'}';
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
    return message;
  } on UnsupportedError catch (e) {
    return _reportFailure(context, 'Could not export: ${e.message}');
  } on PlatformException catch (e) {
    return _reportFailure(
      context,
      'Could not export: ${e.message ?? e.code}',
    );
  } catch (e) {
    return _reportFailure(context, 'Could not export: $e');
  } finally {
    onBusy?.call(false);
  }
}

String? _reportFailure(BuildContext context, String message) {
  if (context.mounted) {
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }
  return message;
}

/// Modal sheet that collects what goes into a review bundle: the user's notes
/// and — when the scan is geotagged — permission to embed the GPS position.
/// It resolves with a [ReviewBundleDraft] via "Choose folder and save"; a
/// close (or barrier dismiss) pops null and nothing is built or written.
///
/// If the scan has no reference measurement yet, the sheet offers a shortcut
/// into the viewer's measure mode: there, tap the ruler icon, tap two points
/// on a span of known true length, and enter that length — the scan's scale
/// is calibrated against it.
class ReviewBundleSheet extends StatefulWidget {
  const ReviewBundleSheet({super.key, required this.scan});

  final Scan scan;

  /// Opens the sheet over [context]; resolves with the draft, or null when
  /// the user closed it.
  static Future<ReviewBundleDraft?> show(
    BuildContext context, {
    required Scan scan,
  }) =>
      showModalBottomSheet<ReviewBundleDraft>(
        context: context,
        isScrollControlled: true,
        builder: (_) => ReviewBundleSheet(scan: scan),
      );

  @override
  State<ReviewBundleSheet> createState() => _ReviewBundleSheetState();
}

class _ReviewBundleSheetState extends State<ReviewBundleSheet> {
  final _notes = TextEditingController();
  bool _includeLocation = false;

  @override
  void dispose() {
    // Swipe-down (or barrier) dismissal must not leave the keyboard up.
    FocusManager.instance.primaryFocus?.unfocus();
    _notes.dispose();
    super.dispose();
  }

  /// Opens the viewer for this scan, whose measure mode (ruler icon → tap two
  /// points on a known span → enter its true length) calibrates the scan's
  /// scale. The viewer mutates this same [Scan] instance, so on return the
  /// rebuild re-checks the calibration and the hint disappears once set.
  Future<void> _measureInViewer() async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => ViewerScreen(scan: widget.scan),
      ),
    );
    if (mounted) setState(() {}); // re-check scan.calibration
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final hasGeo = widget.scan.geo != null;
    final hasReference = widget.scan.calibration != null;

    // Follow the keyboard: pad the sheet by the keyboard inset so the notes
    // field and the actions stay above it (otherwise the keyboard covers the
    // save button on iPhones). Tall content still scrolls inside what's left.
    return Padding(
      padding:
          EdgeInsets.only(bottom: MediaQuery.of(context).viewInsets.bottom),
      child: SafeArea(
        child: ConstrainedBox(
          // Tall content (big text, small screens) scrolls instead of clipping.
          constraints: BoxConstraints(
            maxHeight: MediaQuery.of(context).size.height * 0.85,
          ),
          child: SingleChildScrollView(
            padding:
                const EdgeInsets.fromLTRB(Insets.l, Insets.m, Insets.l, Insets.l),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Semantics(
                        header: true,
                        child: Text(
                          'Export review bundle',
                          style: tt.titleLarge
                              ?.copyWith(fontWeight: FontWeight.w700),
                        ),
                      ),
                    ),
                    // Close affordance: pops null — nothing is exported.
                    IconButton(
                      onPressed: () => Navigator.of(context).pop(),
                      tooltip: 'Close',
                      icon: const Icon(Icons.close),
                    ),
                  ],
                ),
                Text(
                  'Saves a zip with the scan, its report, diagnostics and your '
                  'notes to a folder you choose. Camera recordings are never '
                  'included.',
                  style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                ),
                const SizedBox(height: Insets.s),

                // Optional notes, bundled verbatim.
                TextField(
                  controller: _notes,
                  minLines: 3,
                  maxLines: 5,
                  keyboardType: TextInputType.multiline,
                  // Tap anywhere outside the field drops the keyboard.
                  onTapOutside: (_) =>
                      FocusManager.instance.primaryFocus?.unfocus(),
                  decoration: const InputDecoration(
                    labelText: 'Notes (optional)',
                    hintText: "What went wrong or what should be different? "
                        "e.g. 'far wall is doubled', 'floor tilts'",
                  ),
                ),
                const SizedBox(height: Insets.xs),

                // Opt-in GPS position — only a real choice when the scan has
                // one; otherwise the honest "No location recorded".
                SwitchListTile(
                  value: _includeLocation,
                  onChanged:
                      hasGeo ? (v) => setState(() => _includeLocation = v) : null,
                  contentPadding: EdgeInsets.zero,
                  secondary: Icon(
                    hasGeo ? Icons.location_on : Icons.location_off_outlined,
                  ),
                  title: const Text('Include GPS location'),
                  subtitle: Text(
                    hasGeo
                        ? "Adds the scan's GPS position to the bundle"
                        : 'No location recorded',
                    style: TextStyle(color: cs.onSurfaceVariant),
                  ),
                ),

                // No reference measurement yet → point at the viewer's measure
                // mode (ruler icon → two taps → true length) instead of staying
                // quiet about the missing scale anchor.
                if (!hasReference) ...[
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(
                        Icons.square_foot,
                        size: 18,
                        color: cs.onSurfaceVariant,
                      ),
                      const SizedBox(width: 4),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Text('No reference length yet.'),
                            const SizedBox(height: 2),
                            Text(
                              'In the viewer, tap the ruler icon, tap two '
                              'points on a span of known length, and enter '
                              'that true length — the scan\'s scale is '
                              'calibrated to match.',
                              style: tt.bodySmall
                                  ?.copyWith(color: cs.onSurfaceVariant),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  Align(
                    alignment: Alignment.centerRight,
                    child: TextButton.icon(
                      onPressed: _measureInViewer,
                      icon: const Icon(Icons.square_foot, size: 18),
                      label: const Text('Measure in viewer'),
                    ),
                  ),
                ],
                const SizedBox(height: Insets.xs),

                // Primary action — pops the draft; the caller builds the zip
                // and hands it to the folder picker. A plain (non-icon) button
                // with centered text so a long label wraps instead of
                // overflowing at large text scales.
                FilledButton(
                  onPressed: () => Navigator.of(context).pop(
                    ReviewBundleDraft(
                      notes: _notes.text,
                      includeLocation: _includeLocation,
                    ),
                  ),
                  child: const Text(
                    'Choose folder and save',
                    textAlign: TextAlign.center,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
