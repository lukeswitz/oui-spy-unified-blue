// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

import 'bt_sig_registry.dart';
import 'device_registry.dart';
import 'kin_index.dart';
import 'observation.dart';
import 'signature_engine.dart';
import 'signature_suggest.dart';

enum TraitStrength { strong, medium, weak }

class DeviceTrait {
  const DeviceTrait(this.label, this.value, this.rule, this.strength, {this.note = ''});

  final String label;
  final String value;
  final MatchRule rule;
  final TraitStrength strength;
  final String note;

  String get key => '${rule.kind.name}|${rule.text}|${rule.companyId}|${rule.dataPrefixHex}|${rule.radio?.name}';
}

class DeviceTraits {
  DeviceTraits._();

  static const _wifiProtocolIeOuis = {'0050F2', '000FAC'};

  static String _hex4(int v) => v.toRadixString(16).padLeft(4, '0').toUpperCase();

  static String _firstByte(String hex) {
    final h = hexOnly(hex).toUpperCase();
    return h.length >= 2 ? h.substring(0, 2) : '';
  }

  static List<DeviceTrait> of(ClassifiedDevice d) {
    final o = d.obs;
    final radio = o.kind;
    final out = <DeviceTrait>[];
    final seen = <String>{};
    void add(DeviceTrait t) {
      if (seen.add(t.key)) out.add(t);
    }

    for (final u in [...o.serviceUuids, ...o.serviceData.map((s) => s.uuid)]) {
      final k = SignatureSuggest.uuidKey(u);
      if (k == null) continue;
      final owner = k.length == 4 ? BtSigRegistry.memberUuids[int.parse(k, radix: 16)] : null;
      add(DeviceTrait('Bluetooth service', owner == null ? k : '$k ($owner)',
          MatchRule(RuleKind.serviceUuid, text: k, radio: RadioKind.ble), TraitStrength.strong));
    }
    for (final s in o.serviceData) {
      final k = SignatureSuggest.uuidKey(s.uuid);
      final b = _firstByte(s.dataHex);
      if (k == null || b.isEmpty) continue;
      add(DeviceTrait('Service data', '$k starting $b',
          MatchRule(RuleKind.serviceData, text: k, dataPrefixHex: b, radio: RadioKind.ble), TraitStrength.strong));
    }
    for (final m in o.mfgRecords) {
      final platform = KinIndex.platformCompanies.contains(m.companyId);
      final owner = BtSigRegistry.companies[m.companyId];
      final co = '0x${_hex4(m.companyId)}${owner == null ? '' : ' ($owner)'}';
      final b = _firstByte(m.dataHex);
      if (b.isNotEmpty) {
        add(DeviceTrait('Company data', '$co starting $b',
            MatchRule(RuleKind.manufacturerData, companyId: m.companyId, dataPrefixHex: b, radio: RadioKind.ble),
            platform ? TraitStrength.medium : TraitStrength.strong,
            note: platform ? 'The first byte is the message type, which many phones share' : ''));
      }
      add(DeviceTrait('Bluetooth company', co,
          MatchRule(RuleKind.manufacturerId, companyId: m.companyId, radio: RadioKind.ble),
          platform ? TraitStrength.weak : TraitStrength.medium,
          note: platform ? 'Shared by most phones, computers and watches' : ''));
    }

    final name = o.name.trim();
    if (name.isNotEmpty) {
      final stem = KinIndex.nameStem(o.name);
      if (stem != null) {
        final glob = Suggestion(SuggestionKind.name, stem, [d], sample: name).nameGlob;
        if (glob.length - 1 < name.length) {
          add(DeviceTrait('Name starts with', glob.substring(0, glob.length - 1),
              MatchRule(RuleKind.nameGlob, text: glob, radio: radio), TraitStrength.medium));
        }
      }
      add(DeviceTrait(o.isAp ? 'Network name is' : 'Name is', name,
          MatchRule(RuleKind.nameGlob, text: name, radio: radio), TraitStrength.medium));
    }

    if (radio == RadioKind.wifi) {
      for (final ie in o.vendorIeOuis) {
        final h = hexOnly(ie).toUpperCase();
        if (h.length < 6 || _wifiProtocolIeOuis.contains(h.substring(0, 6))) continue;
        add(DeviceTrait('Wi-Fi vendor element', h.substring(0, 6),
            MatchRule(RuleKind.vendorIeOui, text: h.substring(0, 6), radio: RadioKind.wifi), TraitStrength.medium));
      }
    }

    if (o.mac.isNotEmpty && !o.randomized) {
      final prefix = MacUtil.prefixBytes(o.mac).toUpperCase();
      add(DeviceTrait('Vendor prefix', d.vendor == null ? prefix : '$prefix (${d.vendor})',
          MatchRule(RuleKind.macPrefix, text: prefix, radio: radio), TraitStrength.medium,
          note: 'Every device this maker builds'));
      add(DeviceTrait('Exact address', MacUtil.normalize(o.mac),
          MatchRule(RuleKind.macPrefix, text: MacUtil.normalize(o.mac), radio: radio), TraitStrength.strong,
          note: 'Only this one device'));
    }

    if (radio == RadioKind.wifi && o.hiddenSsid) {
      add(DeviceTrait('Hidden network', 'No network name',
          const MatchRule(RuleKind.hiddenSsid, radio: RadioKind.wifi), TraitStrength.weak,
          note: 'Pair it with another trait and match all'));
    }
    return out;
  }

  static List<DeviceTrait> defaults(List<DeviceTrait> traits) {
    final strong = traits.where((t) => t.strength == TraitStrength.strong && t.label != 'Exact address');
    if (strong.isNotEmpty) return [strong.first];
    final medium = traits.where((t) => t.strength == TraitStrength.medium);
    if (medium.isNotEmpty) return [medium.first];
    return traits.take(1).toList();
  }

  static Signature build({
    required String name,
    required SignatureClass kind,
    required List<DeviceTrait> picked,
    required bool matchAll,
    required bool alert,
    String notes = '',
  }) =>
      Signature(
        id: 'user-${DateTime.now().microsecondsSinceEpoch}',
        name: name,
        kind: kind,
        matchAny: !matchAll,
        rules: [for (final t in picked) t.rule],
        notes: notes,
        alert: alert,
      );

  static int countMatches(Signature sig, Iterable<ClassifiedDevice> devices) {
    if (sig.rules.isEmpty) return 0;
    final engine = SignatureEngine([sig]);
    var n = 0;
    for (final d in devices) {
      if (engine.match(d.obs).any((s) => s.id == sig.id)) n++;
    }
    return n;
  }
}
