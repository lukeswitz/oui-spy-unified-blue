// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:oui_spy/core/classify/device_explain.dart';
import 'package:oui_spy/core/classify/device_registry.dart';
import 'package:oui_spy/core/classify/device_traits.dart';
import 'package:oui_spy/core/classify/signature_engine.dart';
import 'package:oui_spy/core/classify/signature_suggest.dart';
import 'package:oui_spy/core/classify/user_signatures.dart';
import 'package:oui_spy/core/notifications/class_alerts.dart';
import 'package:oui_spy/core/privacy.dart';
import 'package:oui_spy/theme/app_theme.dart';
import 'package:oui_spy/widgets/command_bar.dart';
import 'package:oui_spy/widgets/d/d_header.dart';
import 'package:oui_spy/widgets/info_sheet.dart';

Future<void> showMakeSignatureSheet(BuildContext context, ClassifiedDevice device) =>
    showCommandSheet<void>(context: context, builder: (_) => MakeSignatureSheet(device: device));

class MakeSignatureSheet extends ConsumerStatefulWidget {
  const MakeSignatureSheet({super.key, required this.device});

  final ClassifiedDevice device;

  @override
  ConsumerState<MakeSignatureSheet> createState() => _MakeSignatureSheetState();
}

class _MakeSignatureSheetState extends ConsumerState<MakeSignatureSheet> {
  late final List<DeviceTrait> _traits = DeviceTraits.of(widget.device);
  late final Set<String> _picked = {for (final t in DeviceTraits.defaults(_traits)) t.key};
  late final _name = TextEditingController(text: _defaultName());
  late var _kind = alertableClasses.contains(widget.device.primaryClass)
      ? widget.device.primaryClass!
      : SignatureClass.other;
  var _matchAll = false;
  var _alert = true;
  int? _count;

  String _defaultName() {
    final d = widget.device;
    final n = d.obs.name.trim();
    if (n.isNotEmpty) return n;
    if (d.vendor case final v? when v.isNotEmpty) return '$v devices';
    return DeviceExplain.title(d.guess);
  }

  List<DeviceTrait> get _chosen => [for (final t in _traits) if (_picked.contains(t.key)) t];

  Signature _draft() => DeviceTraits.build(
        name: _name.text.trim().isEmpty ? _defaultName() : _name.text.trim(),
        kind: _kind,
        picked: _chosen,
        matchAll: _matchAll && _chosen.length > 1,
        alert: _alert,
        notes: 'Made from ${DeviceExplain.title(widget.device.guess)}.',
      );

  void _recount() => _count = DeviceTraits.countMatches(_draft(), ref.read(deviceRegistryProvider).devices);

  @override
  void initState() {
    super.initState();
    _recount();
  }

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final sig = _draft();
    final messenger = ScaffoldMessenger.of(context);
    final nav = Navigator.of(context);
    await ref.read(userSignaturesProvider).add(sig);
    nav.pop();
    messenger.showSnackBar(SnackBar(
      content: Text('Saved ${sig.name}. Find it in Settings → Detection & Alerts → Your Lists → My signatures.'),
    ));
  }

  static String _strength(TraitStrength s) => switch (s) {
        TraitStrength.strong => 'Specific',
        TraitStrength.medium => 'Fairly specific',
        TraitStrength.weak => 'Broad',
      };

  @override
  Widget build(BuildContext context) {
    final t = AppTheme.of(context);
    final masked = ref.watch(privacyScreenProvider);
    final body = TextStyle(color: t.textSecondary, fontSize: 14, height: 1.3);
    final n = _count ?? 0;
    return CommandSheet(
      title: 'MAKE A SIGNATURE',
      trailing: IconButton(
        icon: Icon(Icons.info_outline, size: barIconSize(context), color: t.textDim),
        tooltip: 'About making a signature',
        visualDensity: VisualDensity.compact,
        onPressed: () => showInfoSheet(context, t, 'Make a signature', const [
          'A signature is a rule the app checks against every radio it hears, from boards and this phone.',
          'Pick the traits this device shares with others like it. Specific traits match fewer devices.',
          'Any: one checked trait is enough. All: a radio must have every checked trait.',
          'Edit or remove it later in Settings → Detection & Alerts → Your Lists → My signatures.',
        ]),
      ),
      child: _traits.isEmpty
          ? Text(
              'This device sends nothing a signature can match: no name, Bluetooth service, company data or fixed address.',
              style: body,
            )
          : Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text('Pick what this device shares with others like it.', style: body),
                const SizedBox(height: 12),
                const DEyebrow('WHAT TO MATCH'),
                for (final tr in _traits)
                  CheckboxListTile(
                    contentPadding: EdgeInsets.zero,
                    controlAffinity: ListTileControlAffinity.leading,
                    value: _picked.contains(tr.key),
                    onChanged: (v) => setState(() {
                      v == true ? _picked.add(tr.key) : _picked.remove(tr.key);
                      _recount();
                    }),
                    title: Text(tr.label, style: TextStyle(color: t.textPrimary, fontSize: 16, fontWeight: FontWeight.w600)),
                    subtitle: Text(
                      [
                        masked ? ruleSummary(tr.rule, masked: true) : tr.value,
                        [_strength(tr.strength), if (tr.note.isNotEmpty) tr.note].join(' · '),
                      ].join('\n'),
                      style: TextStyle(color: t.textDim, fontSize: 13, height: 1.3),
                    ),
                  ),
                if (_picked.length > 1) ...[
                  const SizedBox(height: 8),
                  SegmentedButton<bool>(
                    segments: const [
                      ButtonSegment(value: false, label: Text('Any trait')),
                      ButtonSegment(value: true, label: Text('All traits')),
                    ],
                    selected: {_matchAll},
                    showSelectedIcon: false,
                    onSelectionChanged: (s) => setState(() {
                      _matchAll = s.first;
                      _recount();
                    }),
                  ),
                ],
                const SizedBox(height: 12),
                Text(
                  _picked.isEmpty
                      ? 'Check at least one trait.'
                      : 'Matches $n radio${n == 1 ? '' : 's'} heard now.',
                  style: TextStyle(color: t.textPrimary, fontSize: 15, fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _name,
                  style: TextStyle(color: t.textPrimary, fontSize: 16),
                  decoration: const InputDecoration(labelText: 'Name'),
                ),
                const SizedBox(height: 8),
                DropdownButtonFormField<SignatureClass>(
                  initialValue: _kind,
                  isExpanded: true,
                  decoration: const InputDecoration(labelText: 'Class'),
                  items: [for (final c in alertableClasses) DropdownMenuItem(value: c, child: Text(c.label))],
                  onChanged: (c) => setState(() => _kind = c ?? _kind),
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text('Alert on new matches', style: TextStyle(color: t.textPrimary, fontSize: 16)),
                  subtitle: Text('Off: matches are only labeled', style: TextStyle(color: t.textDim, fontSize: 13)),
                  value: _alert,
                  onChanged: (v) => setState(() => _alert = v),
                ),
                const SizedBox(height: 8),
                ElevatedButton(
                  onPressed: _picked.isEmpty ? null : _save,
                  child: const Text('SAVE SIGNATURE'),
                ),
              ],
            ),
    );
  }
}
