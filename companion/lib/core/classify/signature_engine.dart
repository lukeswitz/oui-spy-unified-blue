import 'dart:convert';

import '../detector_evidence.dart';
import 'observation.dart';

enum SignatureClass {
  finder('Finder tags'),
  beacon('Beacons'),
  signage('Signage'),
  wearable('Wearables'),
  surveillance('Surveillance'),
  drone('Drones'),
  hacking('Pentest'),
  bodyworn('Wearables'),
  lawEnforcement('Public safety'),
  vehicle('Vehicle'),
  glasses('Glasses'),
  audio('Audio'),
  camera('Cameras'),
  thermostat('Thermostats'),
  lock('Access control'),
  health('Health'),
  home('Home IoT'),
  isp('ISP / routers'),
  mesh('Mesh radios'),
  phone('Phones / PCs'),
  toy('Adult toys'),
  ieee802154('802.15.4 (Zigbee, Thread)'),
  other('Other');

  final String label;
  const SignatureClass(this.label);

  SignatureClass get folded => this == bodyworn ? wearable : this;

  static SignatureClass parse(String? raw) {
    final k = (raw ?? '').toUpperCase();
    for (final c in values) {
      final wire = c.name.replaceAllMapped(RegExp('[A-Z]'), (m) => '_${m[0]}').toUpperCase();
      if (wire == k) return c;
    }
    return other;
  }
}

enum RuleKind {
  oui,
  macPrefix,
  nameContains,
  nameGlob,
  serviceUuid,
  serviceData,
  manufacturerId,
  manufacturerData,
  radioKind,
  hiddenSsid,
  vendorIeOui;

  static RuleKind? parse(String raw) {
    for (final k in values) {
      final wire = k.name.replaceAllMapped(RegExp('[A-Z]'), (m) => '_${m[0]}').toUpperCase();
      if (wire == raw) return k;
    }
    return null;
  }
}

RadioKind? _radio(Object? raw) => switch (raw) {
  'WIFI' => RadioKind.wifi,
  'BLE' => RadioKind.ble,
  _ => null,
};

class MatchRule {
  final RuleKind kind;
  final String text;
  final int companyId;
  final String dataPrefixHex;
  final RadioKind? radio;
  final bool enabled;

  const MatchRule(
    this.kind, {
    this.text = '',
    this.companyId = 0,
    this.dataPrefixHex = '',
    this.radio,
    this.enabled = true,
  });

  static MatchRule? fromJson(Map<String, dynamic> j) {
    final kind = RuleKind.parse(j['kind'] as String? ?? '');
    if (kind == null) return null;
    return MatchRule(
      kind,
      text: j['text'] as String? ?? '',
      companyId: (j['companyId'] as num?)?.toInt() ?? 0,
      dataPrefixHex: j['dataPrefixHex'] as String? ?? '',
      radio: _radio(j['radio']),
      enabled: j['enabled'] as bool? ?? true,
    );
  }

  Map<String, dynamic> toJson() => {
    'kind': _wire(kind.name),
    'text': text,
    'companyId': companyId,
    'dataPrefixHex': dataPrefixHex,
    'radio': switch (radio) {
      RadioKind.wifi => 'WIFI',
      RadioKind.ble => 'BLE',
      null => null,
    },
    'enabled': enabled,
  };
}

String _wire(String camel) => camel.replaceAllMapped(RegExp('[A-Z]'), (m) => '_${m[0]}').toUpperCase();

class Signature {
  final String id;
  final String name;
  final SignatureClass kind;
  final bool enabled;
  final bool matchAny;
  final List<MatchRule> rules;
  final String notes;
  final String attentionNote;
  final int minPeers;
  final int peerWindowSec;
  final bool clusterByOui;
  final bool sequentialMac;
  final Map<String, dynamic>? decode;
  final bool alert;

  const Signature({
    required this.id,
    required this.name,
    required this.kind,
    this.enabled = true,
    this.matchAny = true,
    this.rules = const [],
    this.notes = '',
    this.attentionNote = '',
    this.minPeers = 0,
    this.peerWindowSec = 60,
    this.clusterByOui = false,
    this.sequentialMac = false,
    this.decode,
    this.alert = false,
  });

  bool get cluster => minPeers > 0 || clusterByOui || sequentialMac;

  static Signature fromJson(Map<String, dynamic> j) => Signature(
    id: j['id'] as String,
    name: j['name'] as String? ?? '',
    kind: SignatureClass.parse(j['kind'] as String?).folded,
    enabled: j['enabled'] as bool? ?? true,
    matchAny: j['matchAny'] as bool? ?? true,
    rules: [for (final r in (j['rules'] as List? ?? const [])) ?MatchRule.fromJson(r as Map<String, dynamic>)],
    notes: j['notes'] as String? ?? '',
    attentionNote: j['attentionNote'] as String? ?? '',
    minPeers: (j['minPeers'] as num?)?.toInt() ?? 0,
    peerWindowSec: (j['peerWindowSec'] as num?)?.toInt() ?? 60,
    clusterByOui: j['clusterByOui'] as bool? ?? false,
    sequentialMac: j['sequentialMac'] as bool? ?? false,
    decode: j['decode'] as Map<String, dynamic>?,
    alert: j['alert'] as bool? ?? false,
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'kind': _wire(kind.name),
    'enabled': enabled,
    'matchAny': matchAny,
    'rules': [for (final r in rules) r.toJson()],
    'notes': notes,
    'attentionNote': attentionNote,
    'minPeers': minPeers,
    'peerWindowSec': peerWindowSec,
    'clusterByOui': clusterByOui,
    'sequentialMac': sequentialMac,
    'alert': alert,
  };

  static List<Signature> parseCatalog(String json) {
    final d = jsonDecode(json) as Map<String, dynamic>;
    return [for (final f in d['fleets'] as List) Signature.fromJson(f as Map<String, dynamic>)];
  }
}

const teslaIBeaconMfgPrefix = '021574278BDAB64445208F0C720EAF059935';
const _wifiProtocolIeOuis = {'0050F2', '000FAC'};
const _appleContinuityPrefixes = {'05', '07', '08', '09', '0A', '0B', '0C', '0D', '0E', '0F', '10'};

bool isAppleContinuity(Observation o) =>
    o.mfgRecords.any((r) => r.companyId == 0x004C && _appleContinuityPrefixes.contains(_take2(r.dataHex)));

int? appleFindMyDeviceType(Observation o) {
  for (final r in o.mfgRecords) {
    if (r.companyId != 0x004C) continue;
    final h = hexOnly(r.dataHex);
    var i = 0;
    while (i + 4 <= h.length) {
      final type = int.parse(h.substring(i, i + 2), radix: 16);
      final len = int.parse(h.substring(i + 2, i + 4), radix: 16);
      if (len == 0 || i + 4 + len * 2 > h.length) break;
      if (type == 0x12) return (int.parse(h.substring(i + 4, i + 6), radix: 16) >> 4) & 0x3;
      i += 4 + len * 2;
    }
  }
  return null;
}

const iosHiddenAppleSignature = Signature(
  id: 'ios-apple-hidden',
  name: 'Possibly Apple, hidden by iOS',
  kind: SignatureClass.other,
  notes: 'iOS removes Apple manufacturer data from scan results, so an Apple advert reaches the app with no name, '
      'services or data. Other devices that send only flags look the same until a short connection checks their services.',
);

const gattFindMyService = 'FD43';
const gattAirTagService = 'FD44';
const gattFindMyInfoService = '87290102-3C51-43B1-A1A9-11B9DC38478B';
const gattFindMyNameChar = '6AA50003-6352-4D57-A7B4-003A416FBB0B';
const gattAncsService = '7905F431-B5CE-4E99-A40F-4B1E122D00D0';
const gattAmsService = '89D3502B-0F36-433A-8EF4-C502AD55F8DC';
const gattDeviceInfoService = '180A';
const gattModelNumberChar = '2A24';

final _appleModelId = RegExp(r'^(iPhone|iPad|Watch|Mac[A-Za-z]*)\d+,\d+$');

bool advertEmpty(Observation o) =>
    o.name.isEmpty && o.serviceUuids.isEmpty && o.serviceData.isEmpty && o.mfgRecords.isEmpty;

String? gattClassId(Observation o) {
  bool has(String u) => o.gattServices.any((g) => uuidAliases(g).contains(u));
  final apple = _appleModelId.firstMatch(o.gattModel.trim())?.group(1);
  if (apple == 'Watch') return 'fleet-apple-watch';
  if (apple != null) return 'fleet-apple-device';
  final m = o.gattModel.toLowerCase();
  if (has(gattFindMyInfoService)) {
    if (m.startsWith('watch')) return 'fleet-apple-watch';
    if (RegExp(r'airpods|beats|^left$|^right$').hasMatch(m)) return 'fleet-apple-audio';
  }
  if (has(gattAirTagService) || has(gattFindMyService) || has(gattFindMyInfoService)) return 'fleet-airtag';
  if (has(gattAncsService) || has(gattAmsService)) return 'fleet-apple-device';
  return null;
}

bool isFindMyPayload(Observation o) =>
    !isAppleContinuity(o) && o.mfgRecords.any((r) => r.companyId == 0x004C && _take2(r.dataHex) == '12');

String _lowerNameFor = '';
String _lowerNameValue = '';

String _lowerName(String name) {
  if (!identical(name, _lowerNameFor)) {
    _lowerNameFor = name;
    _lowerNameValue = name.toLowerCase();
  }
  return _lowerNameValue;
}

int _unitClass(int c) {
  if (c >= 0x30 && c <= 0x39) return 1;
  if ((c >= 0x61 && c <= 0x7A) || (c >= 0x41 && c <= 0x5A) || c >= 0x80) return 2;
  return 0;
}

bool _glued(int a, int b) {
  final ca = _unitClass(a);
  return ca != 0 && ca == _unitClass(b);
}

/// Whole-word find: "buds" is in "galaxy buds2", "tapo" is not in "gestapo".
bool containsWord(String hay, String needle) {
  if (needle.isEmpty) return false;
  final head = needle.codeUnitAt(0);
  final tail = needle.codeUnitAt(needle.length - 1);
  for (var i = hay.indexOf(needle); i >= 0; i = hay.indexOf(needle, i + 1)) {
    final end = i + needle.length;
    if (i > 0 && _glued(head, hay.codeUnitAt(i - 1))) continue;
    if (end < hay.length && _glued(tail, hay.codeUnitAt(end))) continue;
    return true;
  }
  return false;
}

String _take2(String hex) {
  final h = hexOnly(hex);
  return h.length >= 2 ? h.substring(0, 2) : h;
}

class _Plan {
  final Signature sig;
  final List<MatchRule> rules;
  final List<bool Function(Observation)> other;
  _Plan(this.sig, this.rules, this.other);
}

class _LongOui {
  final String hex;
  final RadioKind? radio;
  final bool bssid;
  final bool vendor;
  final int idx;
  _LongOui(this.hex, this.radio, this.bssid, this.vendor, this.idx);
}

class SignatureEngine {
  final List<Signature> signatures;
  final _plans = <_Plan>[];
  final _alwaysWifi = <int>[];
  final _alwaysBle = <int>[];
  final _namedWifi = <int>[];
  final _namedBle = <int>[];
  final _uuidPlans = <String, List<int>>{};
  final _mfgPlans = <int, List<int>>{};
  final _clusterPlans = <int>[];
  final _clusterSet = <int>{};
  final _bssidWifi = <String, List<int>>{};
  final _bssidBle = <String, List<int>>{};
  final _vendorIe = <String, List<int>>{};
  final _longOui = <_LongOui>[];
  late final Map<String, Signature> byId = {for (final s in signatures) s.id: s};
  late final Set<String> serviceUuidFilter = {
    for (final s in signatures)
      if (s.enabled)
        for (final r in s.rules)
          if (r.enabled && r.kind == RuleKind.serviceUuid)
            ?scanFilterUuid(r.text),
  };

  SignatureEngine(this.signatures) {
    for (final sig in signatures) {
      final idx = _plans.length;
      final active = sig.enabled ? sig.rules.where((r) => r.enabled).toList() : <MatchRule>[];
      final other = <bool Function(Observation)>[];
      final isCluster = sig.enabled && sig.cluster;
      var indexableOnly = active.isNotEmpty;
      for (final r in active) {
        switch (r.kind) {
          case RuleKind.oui:
            _indexOui(r.text, r.radio, idx, bssid: true, vendor: true);
          case RuleKind.macPrefix:
            _indexOui(r.text, r.radio, idx, bssid: true, vendor: false);
          case RuleKind.vendorIeOui:
            _indexOui(r.text, r.radio, idx, bssid: false, vendor: true);
          case RuleKind.serviceUuid:
            if (!isCluster) {
              for (final a in uuidAliases(r.text)) {
                (_uuidPlans[a] ??= []).add(idx);
              }
            }
            if (_compileOther(r) case final f?) other.add(f);
          case RuleKind.manufacturerId || RuleKind.manufacturerData:
            if (!isCluster) (_mfgPlans[r.companyId] ??= []).add(idx);
            if (_compileOther(r) case final f?) other.add(f);
          default:
            indexableOnly = false;
            if (_compileOther(r) case final f?) other.add(f);
        }
      }
      _plans.add(_Plan(sig, active, other));
      if (isCluster) {
        _clusterPlans.add(idx);
        _clusterSet.add(idx);
        continue;
      }
      if (indexableOnly) continue; // reachable via oui/uuid/mfg index
      final needsName = sig.matchAny && active.every(_indexableOrName);
      final wifiList = needsName ? _namedWifi : _alwaysWifi;
      final bleList = needsName ? _namedBle : _alwaysBle;
      switch (_radioScope(active)) {
        case RadioKind.wifi:
          wifiList.add(idx);
        case RadioKind.ble:
          bleList.add(idx);
        case null:
          wifiList.add(idx);
          bleList.add(idx);
      }
    }
  }

  static bool _indexableOrName(MatchRule r) => switch (r.kind) {
    RuleKind.oui ||
    RuleKind.macPrefix ||
    RuleKind.vendorIeOui ||
    RuleKind.serviceUuid ||
    RuleKind.manufacturerId ||
    RuleKind.manufacturerData ||
    RuleKind.nameContains ||
    RuleKind.nameGlob => true,
    _ => false,
  };

  bool get hasClusters => _clusterPlans.isNotEmpty;

  late final int clusterWindowMs = _clusterPlans.fold<int>(0, (most, idx) {
    final sec = _plans[idx].sig.peerWindowSec;
    final ms = (sec <= 0 ? 60 : sec) * 1000;
    return ms > most ? ms : most;
  });

  List<Signature> clusterMatch(Observation a, Iterable<Observation> devices, int now) {
    if (_clusterPlans.isEmpty) return const [];
    final out = <Signature>[];
    final aOui = _ouiHits(a);
    for (final idx in _clusterPlans) {
      final plan = _plans[idx];
      final s = plan.sig;
      final windowMs = (s.peerWindowSec <= 0 ? 60 : s.peerWindowSec) * 1000;
      if (now - a.lastSeenMs > windowMs) continue;
      final eligible = plan.rules.isEmpty ||
          _fleetHits(a, plan, aOui.contains(idx)) ||
          (s.clusterByOui && (a.name.trim().isEmpty || a.randomized));
      if (!eligible) continue;
      var peers = 1;
      for (final b in devices) {
        if (b.key == a.key || now - b.lastSeenMs > windowMs) continue;
        if (s.clusterByOui && a.oui != b.oui) continue;
        if (s.sequentialMac && (_last16(a.mac) - _last16(b.mac)).abs() > 64) continue;
        if (plan.rules.isNotEmpty && !s.clusterByOui && !_fleetHits(b, plan, _ouiHits(b).contains(idx))) continue;
        peers++;
      }
      if (peers >= (s.minPeers <= 0 ? 3 : s.minPeers)) out.add(s);
    }
    return out;
  }

  static int _last16(String mac) {
    final h = hexOnly(mac);
    return h.length < 4 ? 0 : int.parse(h.substring(h.length - 4), radix: 16);
  }

  List<Signature> match(Observation o) {
    final ouiHit = _ouiHits(o);
    final wifi = o.kind == RadioKind.wifi;
    final cand = <int>{...(wifi ? _alwaysWifi : _alwaysBle)};
    if (o.name.isNotEmpty) cand.addAll(wifi ? _namedWifi : _namedBle);
    for (final i in ouiHit) {
      if (!_clusterSet.contains(i)) cand.add(i);
    }
    for (final u in o.serviceUuids) {
      for (final a in uuidAliases(u)) {
        final l = _uuidPlans[a];
        if (l != null) cand.addAll(l);
      }
    }
    for (final s in o.serviceData) {
      for (final a in uuidAliases(s.uuid)) {
        final l = _uuidPlans[a];
        if (l != null) cand.addAll(l);
      }
    }
    for (final r in o.mfgRecords) {
      final l = _mfgPlans[r.companyId];
      if (l != null) cand.addAll(l);
    }
    final matched = <int>[];
    for (final idx in cand) {
      if (_fleetHits(o, _plans[idx], ouiHit.contains(idx))) matched.add(idx);
    }
    matched.sort();
    if (matched.length > 1) _dropShadowed(o, matched);
    final hits = [for (final idx in matched) _plans[idx].sig.id];
    if (hits.contains('fleet-ibeacon') &&
        hits.any((id) => id != 'fleet-ibeacon' && byId[id]?.kind != SignatureClass.beacon)) {
      hits.remove('fleet-ibeacon');
    }
    if (hits.contains('fleet-osmo') || hits.contains('fleet-dji-power')) hits.remove('fleet-dji');
    if (hits.contains('fleet-meraki')) hits.remove('fleet-cisco');
    if (hits.contains('fleet-cradlepoint-vehicle')) hits.remove('fleet-cradlepoint');
    if (hits.contains('fleet-polar')) hits.remove('fleet-gopro');
    if (hits.contains('fleet-airtag') &&
        !containsWord(_lowerName(o.name), 'airtag') &&
        !_hasUuid(o, uuidAliases('FD44')) &&
        (hits.contains('fleet-apple-device') || hits.contains('fleet-apple-audio') || isAppleContinuity(o))) {
      hits.remove('fleet-airtag');
    }
    if (hits.contains('fleet-airtag') &&
        !containsWord(_lowerName(o.name), 'airtag') &&
        !_hasUuid(o, uuidAliases('FD44'))) {
      final owner = switch (appleFindMyDeviceType(o)) {
        0 => 'fleet-apple-device',
        3 => 'fleet-apple-audio',
        _ => null,
      };
      if (owner != null) {
        final at = hits.indexOf('fleet-airtag');
        hits.removeAt(at);
        if (byId.containsKey(owner) && !hits.contains(owner)) hits.insert(at, owner);
      }
    }
    if (hits.contains(metaGlassesFleetId) && !hasMetaGlassesEvidence(o)) hits.remove(metaGlassesFleetId);
    final gattId = gattClassId(o);
    if (gattId != null && byId.containsKey(gattId)) {
      hits
        ..remove(gattId)
        ..insert(0, gattId);
    }
    if (hits.isEmpty && o.iosConnectable && advertEmpty(o) && o.gattServices.isEmpty) {
      return const [iosHiddenAppleSignature];
    }
    return [
      for (final id in hits)
        if (!brandRows.contains(id)) byId[id]!,
      for (final id in hits)
        if (brandRows.contains(id)) byId[id]!,
    ];
  }

  static const metaGlassesFleetId = 'fleet-meta-glasses';
  static const _metaGlassesTagHex = '4D4554415F52425F474C415353';
  static const _luxotticaOuis = {'985949', '80AA1C', '384712'};
  static final _metaGlassesName = RegExp(r'ray-?ban|wayfarer|oakley meta|meta view|meta rb display', caseSensitive: false);

  static bool hasMetaGlassesEvidence(Observation o) {
    if (o.mfgRecords.any((m) => m.companyId == 0x0D53)) return true;
    if (o.mfgRecords.any((m) =>
        (m.companyId == 0x01AB || m.companyId == 0x058E) &&
        hexOnly(m.dataHex).toUpperCase().contains(_metaGlassesTagHex))) {
      return true;
    }
    if (_metaGlassesName.hasMatch(o.name)) return true;
    final mac = hexOnly(o.mac).toUpperCase();
    return mac.length >= 6 && _luxotticaOuis.contains(mac.substring(0, 6));
  }

  static const brandRows = {'fleet-apple-device', 'fleet-fast-pair', 'fleet-google', 'fleet-microsoft'};

  void _indexOui(String text, RadioKind? radio, int idx, {required bool bssid, required bool vendor}) {
    final hex = hexOnly(text);
    if (hex.isEmpty) return;
    if (hex.length != 6) {
      _longOui.add(_LongOui(hex, radio, bssid, vendor, idx));
      return;
    }
    if (bssid) {
      if (radio != RadioKind.ble) _add(_bssidWifi, hex, idx);
      if (radio != RadioKind.wifi) _add(_bssidBle, hex, idx);
    }
    if (vendor && radio != RadioKind.ble && !_wifiProtocolIeOuis.contains(hex)) _add(_vendorIe, hex, idx);
  }

  static void _add(Map<String, List<int>> m, String k, int idx) {
    final l = m.putIfAbsent(k, () => []);
    if (!l.contains(idx)) l.add(idx);
  }

  static RadioKind? _ruleScope(MatchRule r) => switch (r.kind) {
    RuleKind.vendorIeOui || RuleKind.hiddenSsid => RadioKind.wifi,
    RuleKind.serviceUuid ||
    RuleKind.serviceData ||
    RuleKind.manufacturerId ||
    RuleKind.manufacturerData => r.radio ?? RadioKind.ble,
    _ => r.radio,
  };

  static RadioKind? _radioScope(List<MatchRule> rules) {
    var wifi = false, ble = false, both = false;
    for (final r in rules) {
      switch (_ruleScope(r)) {
        case RadioKind.wifi:
          wifi = true;
        case RadioKind.ble:
          ble = true;
        case null:
          both = true;
      }
    }
    if (both || (wifi && ble)) return null;
    if (wifi) return RadioKind.wifi;
    if (ble) return RadioKind.ble;
    return null;
  }

  static bool _radioOk(Observation o, RadioKind? r) => r == null || o.kind == r;

  static RegExp _glob(String p) {
    final b = StringBuffer('^');
    for (final ch in p.split('')) {
      b.write(
        ch == '*'
            ? '.*'
            : ch == '?'
            ? '.'
            : RegExp.escape(ch),
      );
    }
    b.write(r'$');
    return RegExp(b.toString(), caseSensitive: false);
  }

  static String _asciiGlobPrefix(String pattern) {
    final end = pattern.indexOf(RegExp(r'[*?]'));
    final head = end < 0 ? pattern : pattern.substring(0, end);
    return head.codeUnits.every((c) => c < 0x80) ? head.toLowerCase() : '';
  }

  static bool _hasUuid(Observation o, Set<String> want) =>
      [...o.serviceUuids, ...o.serviceData.map((s) => s.uuid)].any((u) => uuidAliases(u).any(want.contains));

  static bool Function(Observation)? _compileOther(MatchRule r) {
    switch (r.kind) {
      case RuleKind.nameContains:
        if (r.text.trim().isEmpty) return null;
        final needle = r.text.toLowerCase();
        return (o) => _radioOk(o, r.radio) && o.name.isNotEmpty && containsWord(_lowerName(o.name), needle);
      case RuleKind.nameGlob:
        if (r.text.trim().isEmpty) return null;
        final re = _glob(r.text);
        final literal = _asciiGlobPrefix(r.text);
        return (o) =>
            _radioOk(o, r.radio) &&
            o.name.isNotEmpty &&
            _lowerName(o.name).startsWith(literal) &&
            re.hasMatch(o.name);
      case RuleKind.serviceUuid:
        if (r.text.trim().isEmpty) return null;
        final want = uuidAliases(r.text);
        return (o) => _radioOk(o, r.radio) && _hasUuid(o, want);
      case RuleKind.manufacturerId:
        return (o) => _radioOk(o, r.radio) && o.mfgRecords.any((m) => m.companyId == r.companyId);
      case RuleKind.manufacturerData:
        final prefix = hexOnly(r.dataPrefixHex);
        if (prefix.isEmpty) return null;
        return (o) =>
            _radioOk(o, r.radio) &&
            o.mfgRecords.any(
              (m) => (r.companyId == 0 || m.companyId == r.companyId) && hexOnly(m.dataHex).startsWith(prefix),
            );
      case RuleKind.serviceData:
        final prefix = hexOnly(r.dataPrefixHex);
        final aliases = uuidAliases(r.text)..removeWhere((a) => a.isEmpty);
        if (prefix.isEmpty && aliases.isEmpty) return null;
        final contains = r.text.trim().isEmpty && prefix.isNotEmpty;
        return (o) => _radioOk(o, r.radio) && _serviceDataHits(o, aliases, prefix, contains);
      case RuleKind.radioKind:
        return (o) => r.radio == null || o.kind == r.radio;
      case RuleKind.hiddenSsid:
        return (o) => o.hiddenSsid;
      case RuleKind.oui || RuleKind.macPrefix || RuleKind.vendorIeOui:
        return null;
    }
  }

  static bool _serviceDataHits(Observation o, Set<String> aliases, String prefix, bool contains) {
    final rev = contains ? _reverseHexBytes(prefix) : '';
    return o.serviceData.any((rec) {
      if (aliases.isNotEmpty && !uuidAliases(rec.uuid).any(aliases.contains)) return false;
      final data = hexOnly(rec.dataHex);
      if (!contains) return data.startsWith(prefix);
      return data.contains(prefix) || (rev.isNotEmpty && data.contains(rev));
    });
  }

  static String _reverseHexBytes(String hex) {
    final h = hexOnly(hex);
    if (h.length < 2 || h.length.isOdd) return '';
    final b = StringBuffer();
    for (var i = h.length; i >= 2; i -= 2) {
      b.write(h.substring(i - 2, i));
    }
    return b.toString();
  }

  static bool _teslaIBeacon(Observation o) =>
      o.mfgRecords.any((m) => m.companyId == 0x004C && hexOnly(m.dataHex).startsWith(teslaIBeaconMfgPrefix));

  static String? _patternKey(MatchRule r) => switch (r.kind) {
    RuleKind.nameContains => 'n${r.text.toLowerCase()}',
    RuleKind.nameGlob => 'n${r.text.toLowerCase().split(RegExp(r'[*?]')).first}',
    RuleKind.manufacturerData => 'm${r.companyId}:${hexOnly(r.dataPrefixHex).toUpperCase()}',
    _ => null,
  };

  List<String>? _patternHits(Observation o, int idx, bool ouiHit) {
    final p = _plans[idx];
    if (!p.sig.matchAny || ouiHit || brandRows.contains(p.sig.id)) return null;
    final keys = <String>[];
    for (final r in p.rules) {
      if (!_ruleHits(o, r)) continue;
      final k = _patternKey(r);
      if (k == null || k.length < 2) return null;
      keys.add(k);
    }
    return keys.isEmpty ? null : keys;
  }

  void _dropShadowed(Observation o, List<int> matched) {
    final ouiHit = _ouiHits(o);
    final keys = {for (final idx in matched) idx: _patternHits(o, idx, ouiHit.contains(idx))};
    bool covers(String wide, String narrow) =>
        wide.length > narrow.length &&
        wide[0] == narrow[0] &&
        (wide[0] == 'n' ? wide.contains(narrow.substring(1)) : wide.startsWith(narrow));
    final drop = {
      for (final a in matched)
        if (keys[a] case final ak?)
          if (ak.every((k) => matched.any((b) => b != a && (keys[b] ?? const []).any((w) => covers(w, k))))) a,
    };
    if (drop.length < matched.length) matched.removeWhere(drop.contains);
  }

  bool _fleetHits(Observation o, _Plan p, bool ouiHit) {
    if (p.sig.id == 'fleet-ibeacon' && _teslaIBeacon(o)) return false;
    if (p.rules.isEmpty) return false;
    if (!p.sig.matchAny) return p.rules.every((r) => _ruleHits(o, r));
    if (ouiHit) return true;
    return p.other.any((f) => f(o));
  }

  static bool _vendorIeHits(Observation o, String prefix) {
    if (o.kind != RadioKind.wifi) return false;
    final want = hexOnly(prefix);
    if (want.isEmpty || _wifiProtocolIeOuis.contains(want.length >= 6 ? want.substring(0, 6) : want)) return false;
    return o.vendorIeOuis.any((ie) {
      final h = hexOnly(ie);
      if (h.length >= 6 && _wifiProtocolIeOuis.contains(h.substring(0, 6))) return false;
      return h.startsWith(want);
    });
  }

  int evidenceOf(Signature s, Observation o) {
    var ev = 0;
    for (final r in s.rules) {
      if (!r.enabled || !_ruleHits(o, r)) continue;
      ev |= switch (r.kind) {
        RuleKind.oui => MacUtil.matchesPrefix(o.mac, r.text) ? evMacPrefix : evPayload,
        RuleKind.macPrefix => hexOnly(r.text).length >= 12 ? evFullMac : evMacPrefix,
        RuleKind.vendorIeOui => evPayload,
        RuleKind.nameContains || RuleKind.nameGlob => evName,
        RuleKind.serviceUuid => evService,
        RuleKind.serviceData => evService | evPayload,
        RuleKind.manufacturerId => evCompanyId,
        RuleKind.manufacturerData => evCompanyId | evPayload,
        RuleKind.radioKind || RuleKind.hiddenSsid => 0,
      };
    }
    return ev;
  }

  bool _ruleHits(Observation o, MatchRule r) {
    if (r.kind != RuleKind.radioKind && r.radio != null && o.kind != r.radio) return false;
    switch (r.kind) {
      case RuleKind.oui:
        final univ = o.kind == RadioKind.wifi && o.isAp ? MacUtil.wifiOui24Universal(o.mac) : null;
        final want = hexOnly(r.text);
        return MacUtil.matchesPrefix(o.mac, r.text) ||
            _vendorIeHits(o, r.text) ||
            (univ != null && want.length == 6 && univ == want);
      case RuleKind.macPrefix:
        return MacUtil.matchesPrefix(o.mac, r.text);
      case RuleKind.vendorIeOui:
        return _vendorIeHits(o, r.text);
      default:
        return _compileOther(r)?.call(o) ?? false;
    }
  }

  Set<int> _ouiHits(Observation o) {
    final hits = <int>{};
    final macHex = hexOnly(o.mac);
    final oui6 = macHex.length >= 6 ? macHex.substring(0, 6) : macHex;
    final bssid = o.kind == RadioKind.wifi ? _bssidWifi : _bssidBle;
    hits.addAll(bssid[oui6] ?? const []);
    if (o.kind == RadioKind.wifi) {
      final univ = o.isAp ? MacUtil.wifiOui24Universal(o.mac) : null;
      if (univ != null) hits.addAll(bssid[univ] ?? const []);
      for (final ie in o.vendorIeOuis) {
        final h = hexOnly(ie);
        if (h.length < 6 || _wifiProtocolIeOuis.contains(h.substring(0, 6))) continue;
        hits.addAll(_vendorIe[h.substring(0, 6)] ?? const []);
      }
    }
    for (final l in _longOui) {
      if (l.radio != null && l.radio != o.kind) continue;
      if (l.bssid && macHex.isNotEmpty && macHex.startsWith(l.hex)) hits.add(l.idx);
      if (l.vendor && o.kind == RadioKind.wifi) {
        for (final ie in o.vendorIeOuis) {
          final h = hexOnly(ie);
          if (h.length >= 6 && _wifiProtocolIeOuis.contains(h.substring(0, 6))) continue;
          if (h.startsWith(l.hex)) hits.add(l.idx);
        }
      }
    }
    return hits;
  }
}
