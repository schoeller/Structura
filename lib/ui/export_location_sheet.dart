// Location choice for exports that can carry a scan's GPS position
// (E57 coordinateMetadata, the IFC IfcSite) and the doubtful-planes choice
// for the CAD/BIM plane deliverables (R20: firm planes by default, doubtful
// only on request). Shared by the viewer and the capture screen's
// unsaved-scan export so both ask the same way.

import 'package:flutter/material.dart';

import '../export/exporters.dart' show ExportFormat, ExportFormatMeta;
import 'theme.dart';

/// Whether [f] can carry the scan's geotag (and so gets the location ask).
/// The other formats never write a position, so they are never asked.
bool formatCarriesLocation(ExportFormat f) =>
    f == ExportFormat.e57 || f == ExportFormat.ifc;

/// Whether [f] is a CAD/BIM plane deliverable whose fitted planes carry a
/// firm/doubtful standing (R20) — and so gets the doubtful-planes ask when
/// the scan has doubtful planes.
bool formatCarriesPlaneStanding(ExportFormat f) =>
    f == ExportFormat.dxf || f == ExportFormat.ifc;

/// The location ask: the same "Include GPS location" switch the PDF report
/// and the review bundle sheet use — off by default. Resolves true/false on
/// confirm, null when the sheet was dismissed (nothing is exported).
Future<bool?> askExportIncludeLocation(
  BuildContext context,
  ExportFormat f,
) {
  var include = false;
  final tt = Theme.of(context).textTheme;
  final cs = Theme.of(context).colorScheme;
  return showModalBottomSheet<bool>(
    context: context,
    builder: (sheetContext) => StatefulBuilder(
      builder: (context, setSheetState) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(
            Insets.l,
            Insets.m,
            Insets.l,
            Insets.l,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      'Export ${f.label}',
                      style: tt.titleLarge?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  // Close affordance: pops null — nothing is exported.
                  IconButton(
                    onPressed: () => Navigator.of(sheetContext).pop(),
                    tooltip: 'Close',
                    icon: const Icon(Icons.close),
                  ),
                ],
              ),
              Text(
                'Choose whether the ${f.label} file includes the scan’s GPS '
                'position.',
                style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
              ),
              SwitchListTile(
                value: include,
                onChanged: (v) => setSheetState(() => include = v),
                contentPadding: EdgeInsets.zero,
                secondary: const Icon(Icons.location_on),
                title: const Text('Include GPS location'),
                subtitle: Text(
                  "Adds the scan's GPS position to the ${f.label} file",
                  style: TextStyle(color: cs.onSurfaceVariant),
                ),
              ),
              FilledButton(
                onPressed: () => Navigator.of(sheetContext).pop(include),
                child: const Text('Export file', textAlign: TextAlign.center),
              ),
            ],
          ),
        ),
      ),
    ),
  );
}

/// The doubtful-planes ask (R20): the same opt-in pattern as the location
/// ask — off by default, shown in the same place and style, only for DXF/IFC
/// and only when the scan actually has doubtful fitted planes. Resolves
/// true/false on confirm, null when dismissed (nothing is exported).
Future<bool?> askExportIncludeDoubtfulPlanes(
  BuildContext context,
  ExportFormat f,
) {
  var include = false;
  final tt = Theme.of(context).textTheme;
  final cs = Theme.of(context).colorScheme;
  return showModalBottomSheet<bool>(
    context: context,
    builder: (sheetContext) => StatefulBuilder(
      builder: (context, setSheetState) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(
            Insets.l,
            Insets.m,
            Insets.l,
            Insets.l,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      'Export ${f.label}',
                      style: tt.titleLarge?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  // Close affordance: pops null — nothing is exported.
                  IconButton(
                    onPressed: () => Navigator.of(sheetContext).pop(),
                    tooltip: 'Close',
                    icon: const Icon(Icons.close),
                  ),
                ],
              ),
              Text(
                'Choose whether the ${f.label} file also includes the '
                'doubtful planes.',
                style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
              ),
              SwitchListTile(
                value: include,
                onChanged: (v) => setSheetState(() => include = v),
                contentPadding: EdgeInsets.zero,
                secondary: const Icon(Icons.layers),
                title: const Text('Include doubtful planes (separate layer)'),
                subtitle: Text(
                  'Adds planes with thin measured support to the ${f.label} '
                  'file, marked so they cannot be confused with firm ones',
                  style: TextStyle(color: cs.onSurfaceVariant),
                ),
              ),
              FilledButton(
                onPressed: () => Navigator.of(sheetContext).pop(include),
                child: const Text('Export file', textAlign: TextAlign.center),
              ),
            ],
          ),
        ),
      ),
    ),
  );
}
