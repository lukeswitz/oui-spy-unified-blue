// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';
import 'package:oui_spy/core/detector_rules.dart';
import 'package:oui_spy/core/detector_signatures.dart';
import 'package:oui_spy/core/node_filters.dart';
import 'package:oui_spy/core/watchlist_state.dart';
import 'package:oui_spy/features/config/widgets/config_widgets.dart';
import 'package:oui_spy/features/engines/presets_panel.dart';
import 'package:oui_spy/theme/app_theme.dart';
import 'package:oui_spy/widgets/command_bar.dart';

class WatchlistPanel extends ConsumerStatefulWidget {
  const WatchlistPanel({super.key});

  @override
  ConsumerState<WatchlistPanel> createState() => _WatchlistPanelState();
}

class _WatchlistPanelState extends ConsumerState<WatchlistPanel> {
  @override
  Widget build(BuildContext context) {
    final t = AppTheme.of(context);
    final watchlist = ref.watch(watchlistProvider);
    final n = watchlist.entries.length;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const ConfigSectionHeader(label: 'Watchlist', info: [
            'What to Watch For turns on detection built into the board and the app. The watchlist adds your own rules on top: an exact MAC, a vendor prefix, a name, a Bluetooth service or a company ID.',
            'A preset set adds ready-made rules for one kind of gear, such as Axon or Flipper. Use it to watch for gear that What to Watch For has off, or to send the rules to mesh nodes.',
            'A connected board or manager gets the whole list each time it changes.',
          ]),
          ConfigActionRow(
            icon: Icons.add,
            label: 'New rule',
            subtitle: 'Match a MAC, vendor prefix, name, service or company ID',
            onTap: _showEditDialog,
          ),
          ConfigActionRow(
            icon: Icons.library_add_outlined,
            label: 'Add a preset set',
            subtitle: 'Ready-made rules for Axon, Meta glasses, trackers, police gear and more',
            onTap: _pickPreset,
          ),
          ConfigActionRow(
            icon: Icons.playlist_add,
            label: 'Import a list',
            subtitle: 'JSON or CSV file',
            onTap: _import,
          ),
          ConfigActionRow(
            icon: Icons.ios_share,
            label: 'Export the list',
            subtitle: 'JSON file',
            onTap: n == 0 ? null : _export,
          ),
          ConfigActionRow(
            icon: Icons.delete_sweep,
            label: 'Clear list',
            subtitle: 'Remove every rule',
            destructive: true,
            trailing: const SizedBox.shrink(),
            onTap: n == 0 ? null : _confirmClear,
          ),
          const SizedBox(height: 16),
          ConfigSectionHeader(label: n == 0 ? 'Rules' : '$n rule${n == 1 ? '' : 's'}'),
          if (n == 0)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Text('No rules yet. Add one, add a preset set or import a list.',
                  style: TextStyle(color: t.textDim, fontSize: 14)),
            )
          else
            for (final e in watchlist.entries)
              _WatchlistRow(
                entry: e,
                onTap: () => _showEditDialog(e),
                onDelete: () => ref.read(watchlistProvider).remove(e),
              ),
        ],
      ),
    );
  }

  Future<void> _pickPreset() async {
    final p = await showCommandSheet<DetectorPreset>(
      context: context,
      builder: (ctx) => CommandSheet(
        title: 'PRESET SETS',
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (final p in detectorPresets)
              CommandSheetTile(
                icon: Icons.library_add_outlined,
                label: p.name,
                subtitle: '${p.about} · ${p.rows.length} rules',
                onTap: () => Navigator.pop(ctx, p),
              ),
          ],
        ),
      ),
    );
    if (p == null || !mounted) return;
    await showDialog<void>(context: context, builder: (_) => PresetDialog(preset: p));
  }

  Future<void> _confirmClear() async {
    final wl = ref.read(watchlistProvider);
    final n = wl.entries.length;
    final t = AppTheme.of(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: t.surface,
        title: Text('Clear the watchlist?', style: TextStyle(color: t.textPrimary)),
        content: Text('Removes all $n rule${n == 1 ? '' : 's'}. Export the list first to keep a copy.',
            style: TextStyle(color: t.textSecondary, fontSize: 14)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('CANCEL')),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text('CLEAR', style: TextStyle(color: AppTheme.error)),
          ),
        ],
      ),
    );
    if (ok == true) await wl.clear();
  }

  Future<void> _import() async {
    final messenger = ScaffoldMessenger.of(context);
    const typeGroup = XTypeGroup(
      label: 'Watchlist',
      extensions: ['json', 'csv', 'txt'],
      uniformTypeIdentifiers: ['public.json', 'public.comma-separated-values-text', 'public.plain-text'],
    );
    final file = await openFile(acceptedTypeGroups: const [typeGroup]);
    if (file == null) return;
    try {
      if (await file.length() > 2 * 1024 * 1024) {
        messenger.showSnackBar(const SnackBar(content: Text('File too large (max 2 MB)')));
        return;
      }
      final wl = ref.read(watchlistProvider);
      final r = await wl.importText(await file.readAsString());
      final warn = watchlistBudget(wl.enabledEntries).warning;
      messenger.showSnackBar(SnackBar(
        content: Text(
          'Imported ${r.added}, skipped ${r.skipped} (invalid/duplicate)'
          '${warn.isNotEmpty ? ' · $warn' : ''}',
        ),
      ));
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('Import failed: $e')));
    }
  }

  Future<void> _export() async {
    final box = context.findRenderObject() as RenderBox?;
    final origin = box != null ? box.localToGlobal(Offset.zero) & box.size : const Rect.fromLTWH(0, 0, 100, 100);
    final dir = await getTemporaryDirectory();
    final f = File('${dir.path}/ouispy-watchlist.json');
    await f.writeAsString(ref.read(watchlistProvider).exportJson());
    await SharePlus.instance.share(ShareParams(
      files: [XFile(f.path, mimeType: 'application/json')],
      subject: 'OUI-SPY Watchlist',
      sharePositionOrigin: origin,
    ));
  }

  void _showEditDialog([WatchlistEntry? existing]) {
    showDialog(context: context, builder: (_) => _TargetDialog(existing: existing));
  }
}

class _TargetDialog extends ConsumerStatefulWidget {
  const _TargetDialog({this.existing});

  final WatchlistEntry? existing;

  @override
  ConsumerState<_TargetDialog> createState() => _TargetDialogState();
}

class _TargetDialogState extends ConsumerState<_TargetDialog> {
  late final idController = TextEditingController(text: widget.existing?.identifier ?? '');
  late final descController = TextEditingController(text: widget.existing?.description ?? '');
  late var type = widget.existing?.matchType ?? WatchlistMatchType.oui;
  late var enabled = widget.existing?.enabled ?? true;
  String? error;

  @override
  void dispose() {
    idController.dispose();
    descController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = AppTheme.of(context);
    final existing = widget.existing;
    return AlertDialog(
      backgroundColor: t.surface,
      scrollable: true,
      title: Text(existing == null ? 'Add a rule' : 'Edit rule', style: TextStyle(color: t.textPrimary)),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          DropdownButtonFormField<WatchlistMatchType>(
            initialValue: type,
            isExpanded: true,
            decoration: const InputDecoration(labelText: 'Match'),
            items: [
              for (final m in WatchlistMatchType.values)
                if (m != WatchlistMatchType.name || existing?.matchType == WatchlistMatchType.name)
                  DropdownMenuItem(value: m, child: Text(m.title)),
            ],
            onChanged: (m) => setState(() {
              type = m ?? type;
              error = null;
            }),
          ),
          const SizedBox(height: 8),
          TextField(
            controller: idController,
            style: TextStyle(color: t.textPrimary, fontFamily: AppTheme.mono),
            decoration: InputDecoration(
              hintText: ruleHint(type),
              labelText: ruleLabel(type),
              helperText: ruleHelp(type),
              helperMaxLines: 3,
              errorText: error,
            ),
          ),
          const SizedBox(height: 8),
          TextField(
            controller: descController,
            style: TextStyle(color: t.textPrimary),
            decoration: const InputDecoration(hintText: 'e.g. Flock Safety, My tracker', labelText: 'Description'),
          ),
          if (existing != null)
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text('Enabled', style: TextStyle(color: t.textSecondary, fontSize: 12)),
              value: enabled,
              onChanged: (v) => setState(() => enabled = v),
            ),
        ],
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('CANCEL')),
        ElevatedButton(
          onPressed: () {
            final id = normalizeWatchlistId(idController.text, type);
            if (id == null) {
              setState(() => error = 'Not a valid ${type.title.toLowerCase()}');
              return;
            }
            final wl = ref.read(watchlistProvider);
            final desc = descController.text.trim();
            final e = WatchlistEntry(
              identifier: id,
              matchType: type,
              description: desc.length > 31 ? desc.substring(0, 31) : desc,
              enabled: enabled,
            );
            if (wl.entries.any((x) => !identical(x, existing) && watchlistKey(x) == watchlistKey(e))) {
              setState(() => error = 'Already on watchlist');
              return;
            }
            final messenger = ScaffoldMessenger.of(context);
            final next = [
              for (final x in wl.enabledEntries)
                if (!identical(x, existing)) x,
              if (enabled) e,
            ];
            if (existing == null) {
              wl.add(e);
            } else {
              wl.update(existing, e);
            }
            final warn = watchlistBudget(next).warning;
            if (warn.isNotEmpty) messenger.showSnackBar(SnackBar(content: Text(warn)));
            Navigator.pop(context);
          },
          child: Text(existing == null ? 'ADD' : 'SAVE'),
        ),
      ],
    );
  }
}

class SignaturesPanel extends ConsumerWidget {
  const SignaturesPanel({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = AppTheme.of(context);
    final sigMask = ref.watch(detectorSigMaskProvider);
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: t.surface,
        borderRadius: BorderRadius.circular(AppRadius.card),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'SIGNATURES',
            style: TextStyle(color: AppTheme.detector, fontSize: 10, fontWeight: FontWeight.w700, letterSpacing: 2),
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              for (final s in detectorSignatures)
                Expanded(
                  child: Builder(builder: (context) {
                    final on = (sigMask & s.bit) != 0;
                    final c = on ? AppTheme.detector : t.textDim;
                    return Tooltip(
                      message: s.desc,
                      child: InkWell(
                        borderRadius: BorderRadius.circular(AppRadius.control),
                        onTap: () => ref.read(detectorSigMaskProvider.notifier).setBit(s.bit, !on),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 2),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Container(
                                padding: const EdgeInsets.all(8),
                                decoration: BoxDecoration(
                                  color: on ? AppTheme.detector.withValues(alpha: 0.18) : t.background,
                                  borderRadius: BorderRadius.circular(AppRadius.control),
                                  border: Border.all(color: on ? AppTheme.detector.withValues(alpha: 0.5) : t.border),
                                ),
                                child: Icon(s.icon, size: 20, color: c),
                              ),
                              const SizedBox(height: 4),
                              Text(
                                s.short,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                textAlign: TextAlign.center,
                                style: TextStyle(fontSize: 9, height: 1.1, color: c, fontWeight: FontWeight.w600),
                              ),
                            ],
                          ),
                        ),
                      ),
                    );
                  }),
                ),
            ],
          ),
        ],
      ),
    );
  }
}


IconData _ruleIcon(WatchlistMatchType t) => switch (t) {
      WatchlistMatchType.fullMac => Icons.fingerprint,
      WatchlistMatchType.nameContains ||
      WatchlistMatchType.namePrefix ||
      WatchlistMatchType.namePattern ||
      WatchlistMatchType.name =>
        Icons.badge_outlined,
      WatchlistMatchType.companyId || WatchlistMatchType.companyData => Icons.business,
      WatchlistMatchType.wifiProbe || WatchlistMatchType.wifiBeacon => Icons.wifi,
      WatchlistMatchType.makerName => Icons.store_outlined,
      WatchlistMatchType.serviceUuid || WatchlistMatchType.oui => Icons.radar,
    };

class _WatchlistRow extends StatelessWidget {
  const _WatchlistRow({required this.entry, required this.onTap, required this.onDelete});
  final WatchlistEntry entry;
  final VoidCallback onTap;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final t = AppTheme.of(context);
    final id = entry.matchType.isExtRule || entry.matchType == WatchlistMatchType.name || entry.isUuid128
        ? entry.identifier
        : entry.identifier.toUpperCase();
    final sub = [
      if (entry.description.isNotEmpty) entry.description,
      entry.matchType.title,
      if (!entry.enabled) 'Off',
    ].join(' · ');
    return Opacity(
      opacity: entry.enabled ? 1 : 0.5,
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: onTap,
          child: Container(
            padding: const EdgeInsets.symmetric(vertical: 6),
            decoration: BoxDecoration(border: Border(bottom: BorderSide(color: t.border))),
            child: Row(
              children: [
                Icon(_ruleIcon(entry.matchType), size: 22, color: t.textSecondary),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(id,
                          style: TextStyle(
                              color: t.textPrimary, fontSize: 16, fontWeight: FontWeight.w600, fontFamily: AppTheme.mono)),
                      const SizedBox(height: 2),
                      Text(sub, style: TextStyle(color: t.textDim, fontSize: 13)),
                    ],
                  ),
                ),
                IconButton(
                  icon: Icon(Icons.delete_outline, color: t.textSecondary),
                  tooltip: 'Remove $id',
                  onPressed: onDelete,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
