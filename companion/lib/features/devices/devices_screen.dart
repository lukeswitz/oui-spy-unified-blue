// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:oui_spy/core/app_state.dart';
import 'package:oui_spy/core/ble/ble_manager.dart';
import 'package:oui_spy/features/feed/feed_screen.dart' show nestUnderParents, groupClientsProvider, groupClientsAction;
import 'package:oui_spy/core/classify/class_style.dart';
import 'package:oui_spy/core/wardrive_state.dart';
import 'package:oui_spy/core/classify/adv_decoder.dart';
import 'package:oui_spy/core/classify/device_explain.dart';
import 'package:oui_spy/core/classify/device_registry.dart';
import 'package:oui_spy/core/classify/flood.dart';
import 'package:oui_spy/core/classify/fleet_decode.dart';
import 'package:oui_spy/core/classify/observation.dart';
import 'package:oui_spy/core/classify/presence_class.dart';
import 'package:oui_spy/core/db/app_database.dart' show databaseProvider;
import 'package:oui_spy/core/classify/signature_engine.dart';
import 'package:oui_spy/core/classify/signature_suggest.dart';
import 'package:oui_spy/core/oui/oui_lookup_service.dart';
import 'package:oui_spy/core/prefs.dart';
import 'package:oui_spy/theme/app_theme.dart';
import 'package:oui_spy/widgets/command_bar.dart';
import 'package:oui_spy/core/privacy.dart';
import 'package:oui_spy/core/trusted_networks.dart';
import 'package:oui_spy/features/devices/make_signature_sheet.dart';
import 'package:oui_spy/features/devices/suggestions_sheet.dart';
import 'package:oui_spy/features/trusted/trusted_networks_screen.dart';
import 'package:oui_spy/features/wardrive/session_launch.dart';
import 'package:oui_spy/features/feed/device_mute_button.dart';
import 'package:oui_spy/features/feed/device_notes_sheet.dart';
import 'package:oui_spy/core/device_notes.dart';
import 'package:oui_spy/features/feed/detection_row.dart' show trackerRingAction;
import 'package:oui_spy/widgets/d/d_action_grid.dart';
import 'package:oui_spy/widgets/d/d_header.dart';
import 'package:oui_spy/widgets/d/d_spec_row.dart';
import 'package:oui_spy/widgets/scroll_freeze.dart';

enum DeviceSort { recent, rssi, confidence, kind, name, vendor, channel, firstSeen }

Color confidenceColor(Confidence c) => switch (c) {
  Confidence.high => AppTheme.success,
  Confidence.medium => AppTheme.warning,
  Confidence.low => AppTheme.gpsNone,
};


Color rssiColor(int rssi) => rssi >= -60
    ? AppTheme.success
    : rssi >= -75
        ? AppTheme.warning
        : AppTheme.gpsNone;


class DevicesScreen extends ConsumerStatefulWidget {
  const DevicesScreen({super.key, this.embedded = false});
  final bool embedded;

  @override
  ConsumerState<DevicesScreen> createState() => _DevicesScreenState();
}

class _DevicesScreenState extends ConsumerState<DevicesScreen> with ScrollFreeze {
  SignatureClass? _class;
  bool _unclassifiedOnly = false;
  RadioKind? _radio;
  String? _source;
  DeviceSort _sort = DeviceSort.recent;
  bool _sortAscending = false;

  bool _grouped = true;
  List<String> _sectionOrder = const [];
  final Set<String> _expanded = {};

  ({int rev, DeviceSort sort, bool asc, RadioKind? radio, String? source, SignatureClass? cls, bool unc, bool withYou})? _cacheKey;
  ({
    ({List<ClassifiedDevice> rows, Map<ClassifiedDevice, List<ClassifiedDevice>> members, Map<String, String> repKeyOf}) bySsid,
    ({List<ClassifiedDevice> rows, Map<ClassifiedDevice, ClassifiedDevice> parentOf}) nest,
    List<String> sections,
    Map<ClassifiedDevice, String> sectionOf,
  })? _view;
  ({List<ClassifiedDevice> all, Map<SignatureClass, int> counts, int unclassified, List<ClassifiedDevice> ordered, Map<String, Guess> guesses})? _cache;

  static const _kGrouped = 'devicesGroupedView';
  static const _kOrder = 'devicesSectionOrder';
  static const _kExpanded = 'devicesSectionExpanded';
  static const _unclassifiedKey = '__unclassified__';

  @override
  void initState() {
    super.initState();
    final prefs = ref.read(sharedPreferencesProvider);
    _grouped = prefs.getBool(_kGrouped) ?? true;
    _sectionOrder = prefs.getStringList(_kOrder) ?? const [];
    _expanded.addAll(prefs.getStringList(_kExpanded) ?? const []);
  }

  static String _sectionKey(SignatureClass? c) => c?.name ?? _unclassifiedKey;

  void _setGrouped(bool v) {
    setState(() => _grouped = v);
    ref.read(sharedPreferencesProvider).setBool(_kGrouped, v);
  }

  void _toggleCollapsed(String key) {
    setState(() {
      if (!_expanded.remove(key)) _expanded.add(key);
    });
    ref.read(sharedPreferencesProvider).setStringList(_kExpanded, _expanded.toList());
  }

  void _persistOrder(List<String> order) {
    setState(() => _sectionOrder = order);
    ref.read(sharedPreferencesProvider).setStringList(_kOrder, order);
  }

  Future<void> _openArrangeSheet(List<String> present, Map<String, int> counts) {
    final order = [...present];
    return showCommandSheet<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheet) {
          final t = AppTheme.of(ctx);
          return CommandSheet(
            title: 'ARRANGE SECTIONS',
            child: SizedBox(
              height: (order.length * 52.0).clamp(120.0, 440.0),
              child: ReorderableListView.builder(
                buildDefaultDragHandles: false,
                itemCount: order.length,
                onReorderItem: (oldIndex, newIndex) {
                  final item = order.removeAt(oldIndex);
                  order.insert(newIndex, item);
                  setSheet(() {});
                  _persistOrder([...order]);
                },
                itemBuilder: (ctx, i) {
                  final key = order[i];
                  final (label, icon, color) = _sectionVisual(t, key);
                  return ListTile(
                    key: ValueKey('arr:$key'),
                    dense: true,
                    leading: Icon(icon, color: color, size: barIconSize(ctx)),
                    title: Text(label,
                        style: barLabelStyle(ctx, t.textPrimary).copyWith(letterSpacing: 1)),
                    trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                      Text('${counts[key] ?? 0}',
                          style: TextStyle(fontFamily: AppTheme.mono, fontSize: 12, color: t.textSecondary)),
                      SizedBox(width: barGap(ctx)),
                      ReorderableDragStartListener(
                        index: i,
                        child: Icon(Icons.drag_handle, color: t.textDim, size: barIconSize(ctx)),
                      ),
                    ]),
                  );
                },
              ),
            ),
          );
        },
      ),
    );
  }

  List<String> _orderedSections(List<ClassifiedDevice> devices,
      [Map<ClassifiedDevice, ClassifiedDevice> parentOf = const {}]) {
    final counts = <String, int>{};
    for (final d in devices) {
      final k = _sectionKey((parentOf[d] ?? d).primaryClass);
      counts[k] = (counts[k] ?? 0) + 1;
    }
    final present = counts.keys.toSet();
    final result = <String>[];
    for (final k in _sectionOrder) {
      if (present.remove(k)) result.add(k);
    }
    int rank(String k) => k == _unclassifiedKey
        ? SignatureClass.values.length
        : SignatureClass.values.indexWhere((c) => c.name == k);
    final rest = present.toList()..sort((a, b) => rank(a).compareTo(rank(b)));
    return result..addAll(rest);
  }

  Comparator<ClassifiedDevice> _comparator(Map<String, Guess> guesses) {
    final Comparator<ClassifiedDevice> cmp = switch (_sort) {
      DeviceSort.recent => (a, b) => b.obs.lastSeenMs.compareTo(a.obs.lastSeenMs),
      DeviceSort.rssi => (a, b) => b.obs.rssi.compareTo(a.obs.rssi),
      DeviceSort.confidence => (a, b) =>
          guesses[a.obs.key]!.confidence.index.compareTo(guesses[b.obs.key]!.confidence.index),
      DeviceSort.kind => (a, b) =>
          _textKey(a.signatures.isEmpty ? '' : a.signatures.first.kind.label)
              .compareTo(_textKey(b.signatures.isEmpty ? '' : b.signatures.first.kind.label)),
      DeviceSort.name => (a, b) => _textKey(a.obs.name).compareTo(_textKey(b.obs.name)),
      DeviceSort.vendor => (a, b) => _textKey(a.vendor ?? '').compareTo(_textKey(b.vendor ?? '')),
      DeviceSort.channel => (a, b) => (a.obs.channel > 0 ? a.obs.channel : 1 << 30)
          .compareTo(b.obs.channel > 0 ? b.obs.channel : 1 << 30),
      DeviceSort.firstSeen => (a, b) => b.obs.firstSeenMs.compareTo(a.obs.firstSeenMs),
    };
    final Comparator<ClassifiedDevice> dirCmp = _sortAscending ? (a, b) => cmp(b, a) : cmp;
    if (_sort != DeviceSort.recent) return dirCmp;
    return (a, b) {
      final r = a.obs.kind.index.compareTo(b.obs.kind.index);
      return r != 0 ? r : dirCmp(a, b);
    };
  }

  bool _withYouOnly = false;

  bool _matches(ClassifiedDevice d) {
    if (_withYouOnly && !ref.read(deviceRegistryProvider).withYou(d)) return false;
    if (_radio != null && d.obs.kind != _radio) return false;
    if (_source != null && !d.sources.contains(_source)) return false;
    if (_unclassifiedOnly) return d.primaryClass == null;
    if (_class != null) return d.primaryClass == _class || d.signatures.any((s) => s.kind == _class);
    return true;
  }

  int get _filterCount =>
      (_withYouOnly ? 1 : 0) +
      (_radio != null ? 1 : 0) +
      (_source != null ? 1 : 0) +
      (_class != null || _unclassifiedOnly ? 1 : 0);

  static String _sourceLabel(String? s) => switch (s) {
    'esp32' => 'NODE',
    'phone' => 'PHONE',
    _ => 'ALL',
  };

  Future<void> _openFilterSheet(
    Map<SignatureClass, int> counts,
    int unclassified,
  ) {
    return showCommandSheet<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheet) {
          void apply(VoidCallback fn) {
            setState(fn);
            setSheet(() {});
          }

          final t = AppTheme.of(ctx);
          final gap = barGap(ctx);
          return CommandSheet(
            title: 'FILTER',
            trailing: _filterCount == 0
                ? null
                : TextButton(
                    onPressed: () => apply(() {
                      _radio = null;
                      _source = null;
                      _class = null;
                      _unclassifiedOnly = false;
                      _withYouOnly = false;
                    }),
                    child: Text(
                      'RESET',
                      style: barLabelStyle(ctx, AppTheme.accent),
                    ),
                  ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                CommandSheetGroup(
                  label: 'HEARD BY',
                  child: CommandChipGrid(
                    spacing: gap,
                    runSpacing: gap,
                    children: [
                      for (final s in <String?>[null, 'esp32', 'phone'])
                        CommandChip(
                          label: _sourceLabel(s),
                          selected: _source == s,
                          color: switch (s) {
                            'esp32' => AppTheme.warning,
                            'phone' => AppTheme.skySpy,
                            _ => kPillAll,
                          },
                          onTap: () async {
                            if (s == 'phone' && !await ensurePhoneScan(ctx, ref, explicit: true)) {
                              return;
                            }
                            apply(() => _source = s);
                          },
                        ),
                    ],
                  ),
                ),
                CommandSheetGroup(
                  label: 'MOVEMENT',
                  child: CommandChipGrid(
                    spacing: gap,
                    runSpacing: gap,
                    children: [
                      CommandChip(
                        label: 'ALL',
                        selected: !_withYouOnly,
                        color: kPillAll,
                        onTap: () => apply(() => _withYouOnly = false),
                      ),
                      CommandChip(
                        label: 'WITH YOU',
                        selected: _withYouOnly,
                        color: AppTheme.error,
                        onTap: () => apply(() => _withYouOnly = true),
                      ),
                    ],
                  ),
                ),
                CommandSheetGroup(
                  label: 'RADIO',
                  child: CommandChipGrid(
                    spacing: gap,
                    runSpacing: gap,
                    children: [
                      for (final r in <RadioKind?>[
                        null,
                        RadioKind.ble,
                        RadioKind.wifi,
                      ])
                        CommandChip(
                          label: r == null
                              ? 'ALL'
                              : (r == RadioKind.ble ? 'BLE' : 'WIFI'),
                          selected: _radio == r,
                          color: r == null
                              ? kPillAll
                              : (r == RadioKind.ble ? kPillBle : kPillWifi),
                          onTap: () => apply(() => _radio = r),
                        ),
                    ],
                  ),
                ),
                CommandSheetGroup(
                  label: 'CLASS',
                  child: CommandChipGrid(
                    spacing: gap,
                    runSpacing: gap,
                    children: [
                      CommandChip(
                        label: 'ALL',
                        selected: _class == null && !_unclassifiedOnly,
                        color: AppTheme.accent,
                        onTap: () => apply(() {
                          _class = null;
                          _unclassifiedOnly = false;
                        }),
                      ),
                      for (final k in SignatureClass.values)
                        if ((counts[k] ?? 0) > 0)
                          CommandChip(
                            label: k.label.toUpperCase(),
                            count: counts[k],
                            selected: _class == k,
                            color: classColor(k),
                            onTap: () => apply(() {
                              _unclassifiedOnly = false;
                              _class = k;
                            }),
                          ),
                      if (unclassified > 0)
                        CommandChip(
                          label: 'UNCLASSIFIED',
                          count: unclassified,
                          selected: _unclassifiedOnly,
                          color: t.textDim,
                          onTap: () => apply(() {
                            _class = null;
                            _unclassifiedOnly = true;
                          }),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          );
        },
      ),
    );
  }

  static String _textKey(String s) => s.isEmpty ? '\u{10FFFF}' : s.toLowerCase();

  static String _sortLabel(DeviceSort s) => switch (s) {
    DeviceSort.recent => 'TIME',
    DeviceSort.rssi => 'RSSI',
    DeviceSort.confidence => 'CONF',
    DeviceSort.kind => 'CLASS',
    DeviceSort.name => 'NAME',
    DeviceSort.vendor => 'VENDOR',
    DeviceSort.channel => 'CH',
    DeviceSort.firstSeen => 'FIRST SEEN',
  };

  Future<void> _openSortSheet() => showSortSheet<DeviceSort>(
        context: context,
        options: DeviceSort.values,
        label: _sortLabel,
        current: () => _sort,
        ascending: () => _sortAscending,
        onPick: (s) => setState(() {
          if (_sort == s) {
            _sortAscending = !_sortAscending;
          } else {
            _sort = s;
            _sortAscending = false;
          }
        }),
        onToggleDirection: () => setState(() => _sortAscending = !_sortAscending),
      );

  Future<void> _openActionSheet() {
    return showCommandSheet<void>(
      context: context,
      builder: (ctx) => CommandSheet(
        title: 'ACTIONS',
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            CommandSheetTile(
              icon: Icons.phone_iphone,
              label: ref.read(phoneBleSourceProvider).active
                  ? 'STOP SCANNING WITH PHONE'
                  : 'SCAN WITH THIS PHONE',
              subtitle: ref.read(phoneBleSourceProvider).active
                  ? "This phone's Bluetooth is listening too"
                  : "Also listen with this phone's Bluetooth",
              color: ref.read(phoneBleSourceProvider).active
                  ? AppTheme.accent
                  : null,
              onTap: () async {
                Navigator.pop(ctx);
                final src = ref.read(phoneBleSourceProvider);
                if (src.active) {
                  src.setActive(false);
                  if (_source == 'phone') _source = null;
                } else {
                  await ensurePhoneScan(context, ref, explicit: true);
                }
                if (mounted) setState(() {});
              },
            ),
            CommandSheetTile(
              icon: Icons.fingerprint,
              label: 'SUGGESTED SIGNATURES',
              subtitle: switch (SignatureSuggest.of(ref.read(deviceRegistryProvider).devices).length) {
                0 => 'No look-alike unclassified radios yet',
                1 => '1 group of unclassified radios looks alike',
                final n => '$n groups of unclassified radios look alike',
              },
              onTap: () {
                Navigator.pop(ctx);
                showSuggestionsSheet(context);
              },
            ),
            CommandSheetTile(
              icon: Icons.delete_sweep,
              label: 'CLEAR LIST',
              subtitle: 'Forget every device on this tab',
              color: AppTheme.error,
              onTap: () {
                Navigator.pop(ctx);
                ref.read(deviceRegistryProvider).clear();
              },
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final reg = ref.watch(deviceRegistryProvider);
    final t = AppTheme.of(context);
    final rev = userScrolling && _cacheKey != null ? _cacheKey!.rev : reg.rev;
    final key = (rev: rev, sort: _sort, asc: _sortAscending, radio: _radio,
        source: _source, cls: _class, unc: _unclassifiedOnly, withYou: _withYouOnly);
    if (_cache == null || _cacheKey != key) {
      final all = reg.devices.toList();
      final counts = <SignatureClass, int>{};
      var unclassified = 0;
      for (final d in all) {
        final p = d.primaryClass;
        if (p == null) unclassified++;
        for (final k in {for (final s in d.signatures) s.kind, ?p}) {
          counts[k] = (counts[k] ?? 0) + 1;
        }
      }
      final shown = all.where(_matches).toList();
      final guesses = {for (final d in shown) d.obs.key: d.guess};
      shown.sort(_comparator(guesses));
      _cache = (all: all, counts: counts, unclassified: unclassified, ordered: shown, guesses: guesses);
      _cacheKey = key;
    }
    final all = _cache!.all;
    final counts = _cache!.counts;
    final unclassified = _cache!.unclassified;
    final guesses = _cache!.guesses;
    final bleMgr = ref.read(bleManagerProvider);
    final nestOn = ref.watch(groupClientsProvider);
    final view = userScrolling && _view != null
        ? _view!
        : _view = () {
            final bySsid = groupDevicesBySsid(_cache!.ordered);
            final nest = nestOn
                ? nestUnderParents(bySsid.rows, (d) => d.obs.key, (d) {
                    final ap = clientApKey(bleMgr, d.obs);
                    return ap == null ? null : bySsid.repKeyOf[ap] ?? ap;
                  })
                : (rows: bySsid.rows, parentOf: Map<ClassifiedDevice, ClassifiedDevice>.identity());
            return (
              bySsid: bySsid,
              nest: nest,
              sections: _orderedSections(nest.rows, nest.parentOf),
              sectionOf: {
                for (final d in nest.rows) d: _sectionKey((nest.parentOf[d] ?? d).primaryClass),
              },
            );
          }();
    final bySsid = view.bySsid;
    final nest = view.nest;
    final ordered = nest.rows;
    final shown = ordered;
    final flood = reg.pairingFlood.notice;
    final beaconFlood = reg.beaconFlood.notice;
    final content = frozenWhileScrolling(() => Column(
          children: [
            CommandHeader(
              title: 'DEVICES',
              count: _filterCount > 0 ? '${shown.length}/${all.length}' : '${all.length}',
              actions: [
                CommandBarAction(
                  icon: Icons.filter_alt,
                  label: 'Filter',
                  active: _filterCount > 0,
                  onTap: () => _openFilterSheet(counts, unclassified),
                ),
                CommandBarAction(
                  icon: _sortAscending ? Icons.arrow_upward : Icons.arrow_downward,
                  label: 'Sort: ${_sortLabel(_sort)}',
                  onTap: _openSortSheet,
                ),
                CommandBarAction(
                  icon: _grouped ? Icons.category : Icons.view_list,
                  label: _grouped ? 'Grouped' : 'Flat',
                  active: _grouped,
                  onTap: () => _setGrouped(!_grouped),
                ),
                groupClientsAction(ref),
                CommandBarAction(
                  icon: Icons.more_vert,
                  label: 'More',
                  onTap: _openActionSheet,
                ),
              ],
              chips: [
                          if (_radio != null)
                            CommandActiveChip(
                              label: _radio == RadioKind.ble ? 'BLE' : 'WIFI',
                              color: AppTheme.accent,
                              onClear: () => setState(() => _radio = null),
                            ),
                          if (_source != null)
                            CommandActiveChip(
                              label: _sourceLabel(_source),
                              color: AppTheme.accent,
                              onClear: () => setState(() => _source = null),
                            ),
                          if (_class != null || _unclassifiedOnly)
                            CommandActiveChip(
                              label: _unclassifiedOnly
                                  ? 'UNCLASSIFIED'
                                  : _class!.label.toUpperCase(),
                              color: AppTheme.accent,
                              onClear: () => setState(() {
                                _class = null;
                                _unclassifiedOnly = false;
                              }),
                            ),
              ],
            ),
            if (flood != null)
              _FloodBanner(notice: flood, onDismiss: reg.pairingFlood.dismiss),
            if (beaconFlood != null)
              _FloodBanner(notice: beaconFlood, onDismiss: reg.beaconFlood.dismiss),
            const Divider(height: 1),
            Expanded(
              child: shown.isEmpty
                  ? CommandEmptyState(
                      icon: Icons.devices_other,
                      title: 'NO DEVICES',
                      message: reg.ready
                          ? 'Devices heard by the connected node or this phone appear here, grouped by signature class.'
                          : 'Loading signature catalog.',
                    )
                  : scrollFreeze(Align(
                      alignment: Alignment.topCenter,
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 860),
                        child: _grouped
                            ? _GroupedDeviceList(
                                devices: ordered,
                                guesses: guesses,
                                sectionKeyOf: (d) => view.sectionOf[d]!,
                                nested: nest.parentOf,
                                members: bySsid.members,
                                order: view.sections,
                                expanded: _expanded,
                                onToggle: _toggleCollapsed,
                                onArrange: _openArrangeSheet,
                              )
                            : ListView.builder(
                                padding: EdgeInsets.symmetric(vertical: barGap(context)),
                                itemCount: ordered.length,
                                itemBuilder: (context, i) => nestedRow(
                                  nest.parentOf.containsKey(ordered[i]),
                                  DeviceRow(
                                    device: ordered[i],
                                    guess: guesses[ordered[i].obs.key]!,
                                    members: bySsid.members[ordered[i]] ?? const [],
                                  ),
                                ),
                              ),
                      ),
                    )),
            ),
          ],
        ));
    if (widget.embedded) return content;
    return Scaffold(
      backgroundColor: t.background,
      body: SafeArea(bottom: false, child: content),
    );
  }
}

class _FloodBanner extends StatelessWidget {
  const _FloodBanner({required this.notice, required this.onDismiss});

  final FloodNotice notice;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    final gap = barGap(context);
    return Material(
      color: AppTheme.error.withValues(alpha: 0.14),
      borderRadius: BorderRadius.circular(AppRadius.card),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onDismiss,
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: gap * 2, vertical: gap),
          child: Row(
            children: [
              Icon(
                Icons.warning_amber,
                size: barIconSize(context),
                color: AppTheme.error,
              ),
              SizedBox(width: gap),
              Expanded(
                child: Text(
                  notice.families.isEmpty
                      ? notice.line()
                      : '${notice.line()} · ${notice.families.join(', ')}',
                  style: barLabelStyle(context, AppTheme.error),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

(String, IconData, Color) _sectionVisual(ResolvedTheme t, String key) {
  if (key == '__unclassified__') {
    return ('UNCLASSIFIED', Icons.devices_other, t.textDim);
  }
  final c = SignatureClass.values
      .firstWhere((e) => e.name == key, orElse: () => SignatureClass.other);
  return (c.label.toUpperCase(), classIcon(c), classColor(c));
}

class _HeadRef {
  const _HeadRef(this.sectionKey, this.count);
  final String sectionKey;
  final int count;
}

class _GroupedDeviceList extends StatelessWidget {
  const _GroupedDeviceList({
    required this.devices,
    required this.guesses,
    required this.sectionKeyOf,
    required this.order,
    required this.expanded,
    required this.onToggle,
    required this.onArrange,
    required this.nested,
    required this.members,
  });

  final Map<ClassifiedDevice, ClassifiedDevice> nested;
  final Map<ClassifiedDevice, List<ClassifiedDevice>> members;
  final List<ClassifiedDevice> devices;
  final Map<String, Guess> guesses;
  final String Function(ClassifiedDevice) sectionKeyOf;
  final List<String> order;
  final Set<String> expanded;
  final void Function(String key) onToggle;
  final void Function(List<String> order, Map<String, int> counts) onArrange;

  @override
  Widget build(BuildContext context) {
    final groups = <String, List<ClassifiedDevice>>{};
    for (final d in devices) {
      (groups[sectionKeyOf(d)] ??= []).add(d);
    }
    final counts = {for (final k in order) k: groups[k]?.length ?? 0};
    final flat = <Object>[];
    for (final key in order) {
      flat.add(_HeadRef(key, counts[key] ?? 0));
      if (expanded.contains(key)) flat.addAll(groups[key] ?? const <ClassifiedDevice>[]);
    }
    return ListView.builder(
      padding: EdgeInsets.symmetric(vertical: barGap(context)),
      itemCount: flat.length,
      itemBuilder: (context, i) {
        final item = flat[i];
        if (item is _HeadRef) {
          return _SectionHeader(
            key: ValueKey('head:${item.sectionKey}'),
            sectionKey: item.sectionKey,
            count: item.count,
            collapsed: !expanded.contains(item.sectionKey),
            onToggle: () => onToggle(item.sectionKey),
            onArrange: () => onArrange(order, counts),
          );
        }
        final d = item as ClassifiedDevice;
        return nestedRow(
          nested.containsKey(d),
          DeviceRow(
            key: ValueKey('dev:${d.obs.key}'),
            device: d,
            guess: guesses[d.obs.key]!,
            members: members[d] ?? const [],
          ),
        );
      },
    );
  }
}

class _SectionHeader extends StatelessWidget {
  const _SectionHeader({
    super.key,
    required this.sectionKey,
    required this.count,
    required this.collapsed,
    required this.onToggle,
    required this.onArrange,
  });

  final String sectionKey;
  final int count;
  final bool collapsed;
  final VoidCallback onToggle;
  final VoidCallback onArrange;

  @override
  Widget build(BuildContext context) {
    final t = AppTheme.of(context);
    final gap = barGap(context);
    final (label, icon, color) = _sectionVisual(t, sectionKey);
    return Material(
      color: color.withValues(alpha: 0.10),
      borderRadius: BorderRadius.circular(AppRadius.card),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onToggle,
        child: DecoratedBox(
          decoration: BoxDecoration(
            border: Border(
              left: BorderSide(color: color, width: 3),
              bottom: BorderSide(color: t.border),
            ),
          ),
          child: Padding(
            padding: EdgeInsets.fromLTRB(gap * 2, gap * 1.5, gap, gap * 1.5),
            child: Row(
              children: [
                Icon(collapsed ? Icons.chevron_right : Icons.expand_more,
                    size: barIconSize(context), color: t.textSecondary),
                SizedBox(width: gap),
                Icon(icon, size: barIconSize(context), color: color),
                SizedBox(width: gap),
                Expanded(
                  child: Text(
                    label,
                    style: barLabelStyle(context, t.textPrimary)
                        .copyWith(letterSpacing: 1, fontWeight: FontWeight.w700),
                  ),
                ),
                Container(
                  padding: EdgeInsets.symmetric(horizontal: gap, vertical: 2),
                  decoration: BoxDecoration(
                    color: color.withValues(alpha: 0.18),
                    borderRadius: BorderRadius.circular(AppRadius.control),
                  ),
                  child: Text('$count',
                      style: TextStyle(
                          fontFamily: AppTheme.mono,
                          fontSize: 12,
                          color: color,
                          fontWeight: FontWeight.w700)),
                ),
                IconButton(
                  tooltip: 'Arrange sections',
                  visualDensity: VisualDensity.compact,
                  onPressed: onArrange,
                  icon: Icon(Icons.drag_handle,
                      size: barIconSize(context), color: t.textDim),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class DeviceRow extends ConsumerWidget {
  const DeviceRow({super.key, required this.device, required this.guess, this.members = const []});

  final ClassifiedDevice device;
  final Guess guess;
  final List<ClassifiedDevice> members;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = AppTheme.of(context);
    final gap = barGap(context);
    final o = device.obs;
    final vendor = o.mac.isEmpty
        ? null
        : ref.read(ouiLookupProvider).lookup(o.mac);
    final priv = ref.watch(privacyScreenProvider);
    final reg = ref.read(deviceRegistryProvider);
    final label = o.name.isNotEmpty
        ? null
        : DeviceExplain.listLabel(
            o,
            signatureNames: device.signatureNames,
            vendor: vendor,
            guessed: guess,
          );
    final network = o.name.isEmpty && o.isAp ? 'Hidden network' : null;
    final alias = o.mac.isEmpty ? null : ref.watch(deviceNotesProvider)[DeviceNotesNotifier.keyOf(o.mac)]?.name;
    final title = alias != null && alias.isNotEmpty
        ? alias
        : o.name.isNotEmpty
        ? maskName(o.name, priv)
        : o.gattModel.isNotEmpty
            ? o.gattModel
            : network ?? (o.mac.isNotEmpty ? maskMac(o.mac, priv) : o.key);
    final withYou = reg.withYou(device);
    final live = [
      for (final s in device.signatures)
        if (s.decode case final d?) ...FleetDecode.decode(d, o).where((f) => f.live),
    ];
    final ble = o.kind == RadioKind.ble;
    final kinds = {for (final s in device.signatures) s.kind}.toList();
    final accent = kinds.isEmpty
        ? (ble ? t.textDim : AppTheme.wardrive)
        : classColor(kinds.first);
    final text = Theme.of(context).textTheme;
    final iconSize = barIconSize(context) * 0.75;
    final auth = o.authMode;
    final authMeta = auth == null ? null : wifiAuthMeta(auth);
    final metaStyle = text.bodySmall?.copyWith(color: t.textDim);
    final tagSize = (text.labelSmall?.fontSize ?? 11) * 0.95;
    final mono = TextStyle(fontFamily: AppTheme.mono);
    final flags = deviceFlagIcons(t,
        hidden: o.hiddenSsid, randomized: o.randomized, withYou: withYou, size: iconSize);
    final classLine = <TextSpan>[
      if (kinds.isNotEmpty)
        TextSpan(
          text: kinds.first.label.toUpperCase(),
          style: barLabelStyle(context, classColor(kinds.first)).copyWith(fontSize: tagSize),
        ),
      if (label != null && label != title) TextSpan(text: label),
      for (final f in live)
        TextSpan(
          text: f.display.toUpperCase(),
          style: barLabelStyle(context, f.emphasis ? AppTheme.error : AppTheme.accent).copyWith(fontSize: tagSize),
        ),
      if (!ble && o.channel > 0) TextSpan(text: 'CH ${o.channel}', style: mono),
    ];
    final shownMac = members.length > 1
        ? '${members.length} MACs'
        : o.mac.isEmpty
            ? ''
            : maskMac(o.mac, priv);
    final idLine = <TextSpan>[
      if (shownMac.isNotEmpty && shownMac != title) TextSpan(text: shownMac, style: mono),
      if (vendor != null && vendor.isNotEmpty) TextSpan(text: vendor),
    ];
    List<TextSpan> joined(List<TextSpan> spans) => [
          for (final (i, s) in spans.indexed) ...[
            if (i > 0) const TextSpan(text: ' · '),
            s,
          ],
        ];
    return Padding(
      padding: EdgeInsets.zero,
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: () => showCommandSheet<void>(
            context: context,
            builder: (_) => DeviceDetailSheet(device: device, vendor: vendor, members: members),
          ),
          child: Container(
            decoration: BoxDecoration(
              border: Border(bottom: BorderSide(color: t.border)),
            ),
            padding: const EdgeInsets.fromLTRB(20, 10, 20, 10),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Padding(
                  padding: EdgeInsets.only(right: gap * 0.8),
                  child: Icon(
                    kinds.isEmpty ? (ble ? Icons.bluetooth : Icons.wifi) : classIcon(kinds.first),
                    size: 24,
                    color: accent,
                  ),
                ),
                Padding(
                  padding: EdgeInsets.only(right: gap * 0.6),
                  child: Icon(Icons.circle, size: gap * 0.8, color: confidenceColor(guess.confidence)),
                ),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Row(
                              children: [
                                Flexible(
                                  child: Text(
                                    title,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: text.bodyMedium?.copyWith(
                                      color: t.textPrimary,
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                ),
                                if (authMeta != null) ...[
                                  SizedBox(width: gap * 0.6),
                                  Icon(auth == 0 ? Icons.lock_open : Icons.lock,
                                      size: iconSize,
                                      color: auth == 0 ? authMeta.$2 : AppTheme.success),
                                  SizedBox(width: gap * 0.25),
                                  Text(authMeta.$1,
                                      style: barLabelStyle(context,
                                          auth == 0 ? authMeta.$2 : AppTheme.success)),
                                ],
                              ],
                            ),
                          ),
                          SizedBox(width: gap),
                          Text(
                            '${o.rssi}',
                            style: TextStyle(
                              color: rssiColor(o.rssi),
                              fontFamily: AppTheme.mono,
                              fontSize: 15,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ],
                      ),
                      SizedBox(height: gap * 0.3),
                      Row(
                        children: [
                          for (final i in flags) ...[i, SizedBox(width: gap * 0.3)],
                          Expanded(
                            child: Text.rich(
                              TextSpan(children: joined(classLine.isEmpty ? idLine : classLine)),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: metaStyle,
                            ),
                          ),
                          SizedBox(width: gap),
                          rssiSparkFor(o, t.border),
                        ],
                      ),
                      if (classLine.isNotEmpty && idLine.isNotEmpty) ...[
                        SizedBox(height: gap * 0.3),
                        Text.rich(
                          TextSpan(children: joined(idLine)),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: metaStyle,
                        ),
                      ],
                    ],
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

String? clientApKey(BleManager ble, Observation o) {
  if (o.kind != RadioKind.wifi || o.isAp) return null;
  final ap = ble.clientAp[o.mac.toLowerCase()];
  return ap == null ? null : 'WIFI:${MacUtil.normalize(ap)}';
}

Widget nestedRow(bool nested, Widget row) =>
    nested ? Padding(padding: const EdgeInsets.only(left: 28), child: row) : row;

List<Widget> deviceFlagIcons(ResolvedTheme t,
        {required bool hidden, required bool randomized, required bool withYou, required double size}) =>
    [
      if (hidden)
        Tooltip(message: 'Hidden network', child: Icon(Icons.visibility_off, size: size, color: AppTheme.warning)),
      if (randomized) Tooltip(message: 'Random MAC', child: Icon(Icons.shuffle, size: size, color: t.textDim)),
      if (withYou)
        Tooltip(message: 'With you', child: Icon(Icons.directions_walk, size: size, color: AppTheme.error)),
    ];

Widget rssiSparkFor(Observation o, Color track) => _RssiSpark(
      samples: [for (final s in o.gpsTrail) if (s.rssi != 0) s.rssi],
      rssi: o.rssi,
      rssiMin: o.rssiMin,
      rssiMax: o.rssiMax,
      color: rssiColor(o.rssi),
      track: track,
    );

class _RssiSpark extends StatelessWidget {
  const _RssiSpark({
    required this.samples,
    required this.rssi,
    required this.rssiMin,
    required this.rssiMax,
    required this.color,
    required this.track,
  });

  final List<int> samples;
  final int rssi;
  final int rssiMin;
  final int rssiMax;
  final Color color;
  final Color track;

  @override
  Widget build(BuildContext context) {
    return CustomPaint(
      size: const Size(52, 15),
      painter: _RssiSparkPainter(samples, rssi, rssiMin, rssiMax, color, track),
    );
  }
}

class _RssiSparkPainter extends CustomPainter {
  _RssiSparkPainter(this.samples, this.rssi, this.rssiMin, this.rssiMax, this.color, this.track);

  final List<int> samples;
  final int rssi;
  final int rssiMin;
  final int rssiMax;
  final Color color;
  final Color track;

  static const double _lo = -100;
  static const double _hi = -30;

  double _n(num v) => ((v - _lo) / (_hi - _lo)).clamp(0.0, 1.0);

  @override
  void paint(Canvas canvas, Size size) {
    final line = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    final pts = samples.length > 14 ? samples.sublist(samples.length - 14) : samples;
    if (pts.length >= 2) {
      final path = Path();
      for (var i = 0; i < pts.length; i++) {
        final x = size.width * i / (pts.length - 1);
        final y = size.height * (1 - _n(pts[i]));
        if (i == 0) {
          path.moveTo(x, y);
        } else {
          path.lineTo(x, y);
        }
      }
      canvas.drawPath(path, line);
      canvas.drawCircle(Offset(size.width, size.height * (1 - _n(pts.last))), 1.8, Paint()..color = color);
      return;
    }
    final y = size.height / 2;
    canvas.drawLine(Offset(0, y), Offset(size.width, y), Paint()
      ..color = track
      ..strokeWidth = 1);
    canvas.drawLine(Offset(size.width * _n(rssiMin), y), Offset(size.width * _n(rssiMax), y), Paint()
      ..color = color
      ..strokeWidth = 2
      ..strokeCap = StrokeCap.round);
    canvas.drawCircle(Offset(size.width * _n(rssi), y), 2.2, Paint()..color = color);
  }

  @override
  bool shouldRepaint(_RssiSparkPainter old) =>
      old.rssi != rssi || old.samples.length != samples.length || old.color != color;
}

class DeviceDetailSheet extends ConsumerWidget {
  const DeviceDetailSheet({super.key, required this.device, this.vendor, this.members = const []});

  final ClassifiedDevice device;
  final String? vendor;
  final List<ClassifiedDevice> members;

  void _foxhunt(BuildContext context, WidgetRef ref) {
    final o = device.obs;
    final router = GoRouter.of(context);
    final messenger = ScaffoldMessenger.of(context);
    Navigator.of(context).maybePop();
    ref.read(appStateProvider).setFoxhunterTarget(o.mac, channel: o.channel);
    messenger.showSnackBar(
      SnackBar(
        content: Text('Foxhunting ${o.mac.substring(0, 8)}...'),
        backgroundColor: AppTheme.foxhunter,
      ),
    );
    router.push('/engine/foxhunter');
  }

  void _showOnMap(BuildContext context, WidgetRef ref) {
    final fix = device.obs.gpsTrail.last;
    Navigator.of(context).maybePop();
    ref.read(wardriveProvider).requestZoom(fix.lat, fix.lon);
    context.go('/wardrive');
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = AppTheme.of(context);
    final o = device.obs;
    final g = device.guess;
    final connected = ref.read(appStateProvider).isConnected;
    final canFoxhunt = o.mac.isNotEmpty;
    final canRing = o.mac.isNotEmpty &&
        o.kind == RadioKind.ble &&
        (device.primaryClass == SignatureClass.finder ||
            device.signatures.any((s) => s.kind == SignatureClass.finder));
    final fields = [
      for (final m in o.mfgRecords) ...AdvPayloadDecoder.decodeManufacturer(m),
      for (final s in o.serviceData) ...AdvPayloadDecoder.decodeService(s),
    ];
    final decoded = [
      for (final s in device.signatures)
        if (s.decode case final d?) ...FleetDecode.decode(d, o),
    ];
    final classLabel = device.signatures.isNotEmpty
        ? device.signatures.first.kind.label.toUpperCase()
        : 'DEVICE';
    Widget kv(String k, String v, {bool mono = false}) => DSpecRow(label: k, value: v, mono: mono);
    Widget section(String label, List<Widget> rows) => Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 18, bottom: 2),
          child: DEyebrow(label),
        ),
        ...rows,
      ],
    );
    final recent = [...members]..sort((a, b) => b.obs.lastSeenMs.compareTo(a.obs.lastSeenMs));
    final now = DateTime.now().millisecondsSinceEpoch;
    String ago(int ms) {
      final s = ((now - ms) / 1000).round().clamp(0, 1 << 31);
      return s < 60 ? '${s}s ago' : s < 3600 ? '${s ~/ 60}m ago' : '${s ~/ 3600}h ago';
    }
    return SelectionArea(
      child: ConstrainedBox(
      constraints: BoxConstraints(maxHeight: MediaQuery.of(context).size.height * 0.82),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            decoration: BoxDecoration(
              color: t.fill,
              borderRadius: const BorderRadius.vertical(top: Radius.circular(AppRadius.sheet)),
            ),
            padding: const EdgeInsets.fromLTRB(20, 14, 8, 18),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Container(
                      decoration: BoxDecoration(
                        color: t.mark,
                        borderRadius: BorderRadius.circular(AppRadius.chip),
                      ),
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                      child: Text(
                        classLabel,
                        style: Theme.of(context).textTheme.labelSmall?.copyWith(color: t.fill),
                      ),
                    ),
                    const Spacer(),
                    IconButton(
                      tooltip: 'Close',
                      icon: Icon(Icons.close, color: t.onFill),
                      onPressed: () => Navigator.pop(context),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Padding(
                  padding: const EdgeInsets.only(right: 12),
                  child: Text(
                    DeviceExplain.title(g),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.displaySmall?.copyWith(
                          color: t.onFill,
                          fontSize: 24,
                        ),
                  ),
                ),
                if (o.mac.isNotEmpty) ...[
                  const SizedBox(height: 4),
                  Padding(
                    padding: const EdgeInsets.only(right: 12),
                    child: Text(
                      o.mac,
                      style: TextStyle(color: t.onFillDim, fontSize: 12, fontFamily: AppTheme.mono),
                    ),
                  ),
                ],
              ],
            ),
          ),
          Flexible(
            child: SingleChildScrollView(
              padding: const EdgeInsets.symmetric(horizontal: 20),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(top: 14),
                    child: DActionGrid(actions: [
                      if (canFoxhunt)
                        DAction(
                          icon: Icons.gps_fixed,
                          label: connected ? 'Foxhunt this device' : 'Node disconnected',
                          primary: true,
                          onTap: connected ? () => _foxhunt(context, ref) : null,
                        ),
                      DAction(
                        icon: Icons.map,
                        label: o.gpsTrail.isEmpty ? 'No GPS fix for this device' : 'Show on map',
                        onTap: o.gpsTrail.isEmpty ? null : () => _showOnMap(context, ref),
                      ),
                      if (canRing) trackerRingAction(context, ref, o.mac),
                      if (o.mac.isNotEmpty) ...[
                        ?deviceMuteAction(context, ref, o.mac),
                        DAction(
                          icon: Icons.edit_note,
                          label: 'Name, group and notes',
                          onTap: () => showDeviceNotesEditor(context, ref, o.mac),
                        ),
                        DAction(
                          icon: Icons.ios_share,
                          label: 'Export this device',
                          onTap: () => showDeviceExport(context, ref, o.mac),
                        ),
                      ],
                      if (o.isAp && o.name.trim().isNotEmpty)
                        if (ref.watch(trustedNetworksProvider).isTrusted(o.name))
                          const DAction(icon: Icons.verified_user, label: 'Trusted network', onTap: null)
                        else
                          DAction(
                            icon: Icons.verified_user_outlined,
                            label: 'Trust this network',
                            onTap: () => trustNetwork(ref, o.name),
                          ),
                      DAction(
                        icon: Icons.fingerprint,
                        label: 'Make a signature from this device',
                        onTap: () {
                          final nav = Navigator.of(context);
                          nav.pop();
                          showMakeSignatureSheet(nav.context, device);
                        },
                      ),
                    ]),
                  ),
                  if (g.because.isNotEmpty)
                    section('WHY', [
                      Text(g.because, style: TextStyle(color: t.textSecondary, fontSize: 13, height: 1.3)),
                      if (!DeviceExplain.isGeneric(g))
                        Padding(
                          padding: const EdgeInsets.only(top: 6),
                          child: DEyebrow(
                              '${switch (g.confidence) { Confidence.high => 'HIGH', Confidence.medium => 'MEDIUM', Confidence.low => 'LOW' }} confidence',
                              color: confidenceColor(g.confidence)),
                        ),
                    ]),
                  section('IDENTITY', [
                    if (o.mac.isNotEmpty) kv('Address', o.mac, mono: true),
                    if (o.mac.isEmpty) kv('Phone ID', o.key.substring(4), mono: true),
                    if (vendor != null) kv('Vendor', vendor!),
                    if (o.name.isNotEmpty) kv('Name', o.name),
                    if (o.gattModel.isNotEmpty) kv('Model', o.gattModel, mono: true),
                    kv('Address type', DeviceExplain.addressExplain(o)),
                    kv('Signal', '${DeviceExplain.rssiExplain(o.rssi)} (${o.rssiMin} to ${o.rssiMax})'),
                    kv('Heard by', device.sources.join(', ')),
                    if (o.mac.isNotEmpty && !o.randomized)
                      FutureBuilder<List<int>>(
                        future: ref.read(databaseProvider).sightingTimesForMac(o.mac),
                        builder: (context, snap) {
                          final ts = snap.data;
                          if (ts == null) return const SizedBox.shrink();
                          final now = DateTime.now().millisecondsSinceEpoch;
                          const p = PresenceParams();
                          final s = PresenceStats.fromSightings(ts, now, p);
                          if (s == null) return kv('Presence', 'Not in saved history yet');
                          return kv(
                            'Presence',
                            '${classifyPresence(s, now, p).label} · ${s.visitsInWindow} visit'
                                '${s.visitsInWindow == 1 ? '' : 's'} in 7 days · ${ts.length} sightings saved',
                          );
                        },
                      ),
                  ]),
                  if (members.length > 1)
                    section('${members.length} MACS ON THIS NETWORK', [
                      for (final m in recent.take(5))
                        kv(ago(m.obs.lastSeenMs), '${m.obs.mac} · ${m.obs.rssi} dBm', mono: true),
                    ]),
                  if (device.signatures.isNotEmpty)
                    section('SIGNATURES', [
                      for (final s in device.signatures)
                        kv(s.kind.label,
                            [s.name, if (s.attentionNote.isNotEmpty) s.attentionNote].join('\n')),
                    ]),
                  if (decoded.isNotEmpty)
                    section('DECODED', [
                      for (final f in decoded)
                        kv(f.label, f.note.isEmpty ? f.display : '${f.display}\n${f.note}'),
                    ]),
                  if (fields.isNotEmpty)
                    section('ADVERTISEMENT', [for (final f in fields) kv(f.label, f.value)]),
                  if (o.serviceUuids.isNotEmpty)
                    section('SERVICES', [
                      for (final u in o.serviceUuids) kv(u, DeviceExplain.uuidGloss(u) ?? '', mono: true),
                    ]),
                  const SizedBox(height: 16),
                ],
              ),
            ),
          ),
        ],
      ),
      ),
    );
  }
}

({
  List<ClassifiedDevice> rows,
  Map<ClassifiedDevice, List<ClassifiedDevice>> members,
  Map<String, String> repKeyOf,
}) groupDevicesBySsid(List<ClassifiedDevice> rows) {
  final out = <ClassifiedDevice>[];
  final rep = <String, ClassifiedDevice>{};
  final members = Map<ClassifiedDevice, List<ClassifiedDevice>>.identity();
  final repKeyOf = <String, String>{};
  for (final d in rows) {
    final o = d.obs;
    final ssid = o.kind == RadioKind.wifi && o.isAp ? o.name.trim() : '';
    if (ssid.isEmpty) {
      out.add(d);
      continue;
    }
    final r = rep[ssid];
    if (r == null) {
      rep[ssid] = d;
      members[d] = [d];
      out.add(d);
      continue;
    }
    members[r]!.add(d);
    repKeyOf[o.key] = r.obs.key;
  }
  members.removeWhere((_, list) => list.length < 2);
  return (rows: out, members: members, repKeyOf: repKeyOf);
}
