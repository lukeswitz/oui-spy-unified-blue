// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

import 'dart:async';
import 'dart:convert' show utf8;
import 'dart:math' as math;
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show PlatformException, rootBundle;
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:permission_handler/permission_handler.dart' show Permission, PermissionActions, PermissionCheckShortcuts;
import 'package:oui_spy/core/app_state.dart';
import 'package:oui_spy/core/ble/ble_manager.dart';
import 'package:oui_spy/core/capture_recorder.dart';
import 'package:oui_spy/core/debug_log.dart';
import 'package:oui_spy/core/detector_signatures.dart';
import 'package:oui_spy/core/geofence/geofence_filter.dart';
import 'package:oui_spy/core/link/phone_scan.dart';
import 'package:oui_spy/core/zigbee.dart';
import 'package:oui_spy/core/link/wifi_adapter_controller.dart';
import 'package:oui_spy/core/gps/gps_provider.dart';
import 'package:oui_spy/core/ignore_list_state.dart';
import 'package:oui_spy/core/models/detection.dart';
import 'package:oui_spy/core/models/engine.dart';
import 'package:oui_spy/core/oui/oui_lookup_service.dart';
import 'package:oui_spy/core/notifications/notification_service.dart';
import 'package:oui_spy/core/notifications/alert_gate.dart';
import 'package:oui_spy/core/notifications/class_alerts.dart';
import 'package:oui_spy/core/db/app_database.dart' hide Detection;
import 'package:oui_spy/core/classify/bt_sig_registry.dart';
import 'package:oui_spy/core/classify/vendor_class.dart';
import 'package:oui_spy/core/radio_classifier.dart';
import 'package:oui_spy/core/trusted_networks.dart';
import 'package:oui_spy/core/wardrive_state.dart';
import 'package:oui_spy/core/watch_alert_log.dart';
import 'package:oui_spy/core/privacy.dart';
import 'package:wifi_scan/wifi_scan.dart';

import 'beacon_flood.dart';
import 'co_travel.dart';
import 'device_explain.dart';
import 'fast_pair_models.dart';
import 'flood.dart';
import 'kin_index.dart';
import 'smarttag.dart';
import 'observation.dart';
import 'signature_engine.dart';
import 'signature_sets.dart';
import 'user_signatures.dart';

abstract class ObservationSource {
  String get name;
  Stream<Observation> get observations;
  void dispose() {}
}

String _hexBytes(Iterable<int> b) => b.map((x) => x.toRadixString(16).padLeft(2, '0')).join().toUpperCase();

String _uuidLe(List<int> b) {
  final h = _hexBytes(b.reversed);
  if (h.length != 32) return h;
  return '${h.substring(0, 8)}-${h.substring(8, 12)}-${h.substring(12, 16)}-${h.substring(16, 20)}-${h.substring(20)}';
}

class AdvParts {
  final String name;
  final List<String> serviceUuids;
  final List<MfgRecord> mfg;
  final List<ServiceDataRecord> serviceData;
  final int? appearance;
  const AdvParts(this.name, this.serviceUuids, this.mfg, this.serviceData, this.appearance);
}

AdvParts parseAdvStructures(List<int> raw) {
  var name = '';
  final uuids = <String>[];
  final mfg = <MfgRecord>[];
  final sd = <ServiceDataRecord>[];
  int? appearance;
  var i = 0;
  while (i < raw.length) {
    final len = raw[i];
    if (len == 0 || i + 1 + len > raw.length) break;
    final type = raw[i + 1];
    final d = raw.sublist(i + 2, i + 1 + len);
    switch (type) {
      case 0x02 || 0x03:
        for (var j = 0; j + 2 <= d.length; j += 2) {
          uuids.add(_uuidLe(d.sublist(j, j + 2)));
        }
      case 0x04 || 0x05:
        for (var j = 0; j + 4 <= d.length; j += 4) {
          uuids.add(_uuidLe(d.sublist(j, j + 4)));
        }
      case 0x06 || 0x07:
        for (var j = 0; j + 16 <= d.length; j += 16) {
          uuids.add(_uuidLe(d.sublist(j, j + 16)));
        }
      case 0x08 || 0x09:
        if (type == 0x09 || name.isEmpty) name = String.fromCharCodes(d.where((c) => c >= 0x20 && c < 0x7F));
      case 0x16:
        if (d.length >= 2) sd.add(ServiceDataRecord(_uuidLe(d.sublist(0, 2)), _hexBytes(d.sublist(2))));
      case 0x20:
        if (d.length >= 4) sd.add(ServiceDataRecord(_uuidLe(d.sublist(0, 4)), _hexBytes(d.sublist(4))));
      case 0x21:
        if (d.length >= 16) sd.add(ServiceDataRecord(_uuidLe(d.sublist(0, 16)), _hexBytes(d.sublist(16))));
      case 0x19:
        if (d.length >= 2) appearance = d[0] | (d[1] << 8);
      case 0xFF:
        if (d.length >= 2) mfg.add(MfgRecord(d[0] | (d[1] << 8), _hexBytes(d.sublist(2))));
    }
    i += 1 + len;
  }
  return AdvParts(name, uuids, mfg, sd, appearance);
}

Observation observationFromDetection(Detection d) {
  final ble = d.isBleDetection;
  final mac = MacUtil.normalize(d.macAddress);
  final at = d.appTimestamp.millisecondsSinceEpoch;
  final raw = (d.wardrive == null ? null : wardriveAdvRaw[d.wardrive!]) ?? const <int>[];
  final adv = parseAdvStructures(ble ? raw : const []);
  final ieOuis = ble ? const <String>[] : [for (var i = 0; i + 3 <= raw.length; i += 3) _hexBytes(raw.sublist(i, i + 3))];
  final name = d.ssid.isNotEmpty ? d.ssid : (d.deviceName.isNotEmpty ? d.deviceName : adv.name);
  return Observation(
    serviceUuids: adv.serviceUuids,
    mfgRecords: adv.mfg,
    serviceData: adv.serviceData,
    appearance: adv.appearance,
    key: '${d.isZigbeeDetection ? zigbeeKeyPrefix : ble ? 'BLE' : 'WIFI'}:$mac',
    kind: ble ? RadioKind.ble : RadioKind.wifi,
    mac: mac,
    name: name,
    rssi: detectionRssiLast[d] ?? d.rssi,
    rssiMin: math.min(d.rssi, detectionRssiMin[d] ?? d.rssi),
    rssiMax: math.max(d.rssi, detectionRssiMax[d] ?? d.rssi),
    firstSeenMs: at,
    lastSeenMs: math.max(at, detectionLastSeenMs[d] ?? at),
    channel: ble ? 0 : d.channel,
    authMode: ble || d.method != 'wifi_ap' ? null : d.wardrive?.authMode,
    hiddenSsid: !ble && d.method == 'wifi_ap' && d.ssid.trim().isEmpty,
    isAp: !ble && d.method == 'wifi_ap',
    vendorIeOuis: ieOuis,
    detectorMethod: d.engine == Engine.detector ? d.method : null,
    detectorDesc: d.engine == Engine.detector ? d.detector?.filterDescription : null,
    detectorNode: d.engine == Engine.detector && d.sourceNodeId.isNotEmpty ? d.sourceNodeId : null,
    detectorConfidence: d.engine == Engine.detector ? d.detector?.confidence ?? 0 : 0,
    gpsTrail: d.latitude != null && d.longitude != null && !d.approxGps
        ? [GpsSample(at, d.latitude!, d.longitude!, d.rssi)]
        : const [],
  );
}

class EspDetectionSource extends ObservationSource {
  EspDetectionSource(Stream<Detection> detections)
      : observations = detections
            .where((d) => d.nodeId != BleManager.phoneNodeId)
            .map(observationFromDetection);

  @override
  String get name => 'esp32';

  @override
  final Stream<Observation> observations;
}

class PhoneBleSource extends ObservationSource with ChangeNotifier {
  static const scanEvery = Duration(seconds: 20);

  final _out = StreamController<Observation>.broadcast();
  StreamSubscription<List<ScanResult>>? _sub;
  Timer? _timer;
  bool _active = false;
  GpsSample? Function()? here;

  PhoneBleSource({this.here}) {
    _sub = FlutterBluePlus.onScanResults.listen(_onResults);
    if (Platform.isAndroid) {
      _nativeSub = NativePhoneScan.results.listen((r) => _onResults([r]), onError: (Object e) {
        DebugLog.log('CLASSIFY: native phone scan error: $e');
        _nativeOn = false;
        _ownScan = false;
        notifyListeners();
      });
    }
    if (Platform.isIOS) {
      _nativeSub = NativePhoneScan.results.listen((r) => _onResults([r]), onError: (Object e) {
        DebugLog.log('CLASSIFY: locked phone scan error: $e');
        _lockedScanOn = false;
      });
      _lockSub = NativePhoneScan.lockState.listen((locked) {
        if (locked == _locked) return;
        _locked = locked;
        DebugLog.log('CLASSIFY: phone ${locked ? 'locked' : 'unlocked'}');
        unawaited(_syncLockedScan());
      }, onError: (Object e) => DebugLog.log('CLASSIFY: lock state error: $e'));
    }
    _adapterSub = FlutterBluePlus.adapterState.listen((s) {
      if (s != BluetoothAdapterState.on) _nativeOn = false;
      if (s == BluetoothAdapterState.on) {
        if (_foxTarget != null) {
          _foxScan();
        } else {
          _kick();
        }
      }
      notifyListeners();
    });
    _busySub = FlutterBluePlus.isScanning.listen((busy) {
      if (busy) return;
      if (_foxTarget != null) {
        _foxScan();
        return;
      }
      if (_ownScan && !_nativeOn) {
        _ownScan = false;
        notifyListeners();
      }
      if (scanning && _duty == null) {
        Future<void>.delayed(const Duration(milliseconds: 1500), _kick);
      }
    });
  }

  ({int on, int every})? _duty;
  Timer? _dutyOff;

  void setDuty(({int on, int every})? duty) {
    if (duty == _duty) return;
    _duty = duty;
    if (scanning) {
      _stopOwn();
      _apply();
    }
  }

  void _armDutyOff() {
    final duty = _duty;
    _dutyOff?.cancel();
    _dutyOff = duty == null
        ? null
        : Timer(Duration(milliseconds: duty.on), () {
            if (_foxTarget == null) _stopOwn();
          });
  }

  List<String> Function()? lockedServices;
  StreamSubscription<bool>? _lockSub;
  bool _locked = false;
  bool _lockedScanOn = false;

  Future<void> _syncLockedScan() async {
    var want = _locked && scanning && _foxTarget == null && !_linkBusy && radioMask & 0x02 != 0;
    final services = want ? (lockedServices?.call() ?? const <String>[]) : const <String>[];
    want = want && services.isNotEmpty;
    if (want == _lockedScanOn) return;
    _lockedScanOn = want;
    try {
      if (want) {
        final ok = await NativePhoneScan.startFiltered(services);
        DebugLog.log('CLASSIFY: locked phone scan ${ok ? 'on' : 'refused'}, ${services.length} service UUIDs');
        if (!ok) _lockedScanOn = false;
      } else {
        await NativePhoneScan.stop();
        DebugLog.log('CLASSIFY: locked phone scan off');
      }
    } on Exception catch (e) {
      _lockedScanOn = false;
      DebugLog.log('CLASSIFY: locked phone scan failed: $e');
    }
  }

  StreamSubscription<ScanResult>? _nativeSub;
  bool _nativeOn = false;
  bool _nativeSupported = Platform.isAndroid;
  bool _boardLinked = false;

  void _stopOwn() {
    if (_nativeOn) {
      _nativeOn = false;
      _ownScan = false;
      NativePhoneScan.stop();
    } else if (_ownScan && _foxTarget == null) {
      FlutterBluePlus.stopScan();
    }
  }

  void setBoardLinked(bool linked) {
    if (linked == _boardLinked) return;
    _boardLinked = linked;
    if (!scanning) return;
    final wasNative = _nativeOn;
    _stopOwn();
    if (wasNative) _kick();
  }

  StreamSubscription<BluetoothAdapterState>? _adapterSub;
  StreamSubscription<bool>? _busySub;
  DateTime _lastKick = DateTime.fromMillisecondsSinceEpoch(0);
  bool _ownScan = false;

  bool get bluetoothOn => FlutterBluePlus.adapterStateNow == BluetoothAdapterState.on;
  bool get radioListening => _ownScan;

  @override
  String get name => 'phone';

  @override
  Stream<Observation> get observations => _out.stream;

  bool get active => _active;

  bool _boardAllows = true;
  static bool get osForcesActiveScan => Platform.isIOS || Platform.isMacOS;
  bool get blockedByRxOnly => rxOnly && osForcesActiveScan;
  bool _zoneHold = false;
  bool get zoneHold => _zoneHold;
  bool get scanning => _active && _boardAllows && !_zoneHold && !blockedByRxOnly;

  void setZoneHold(bool hold) {
    if (hold == _zoneHold) return;
    _zoneHold = hold;
    DebugLog.log(hold
        ? 'CLASSIFY: phone scan held inside an exclusion zone'
        : 'CLASSIFY: phone scan resumed outside the exclusion zone');
    _apply();
  }

  void setActive(bool on) {
    if (on == _active) return;
    _active = on;
    _apply();
  }

  bool _linkBusy = false;

  void setLinkBusy(bool busy) {
    if (busy == _linkBusy) return;
    _linkBusy = busy;
    if (busy) {
      _stopOwn();
    } else {
      _kick();
    }
    unawaited(_syncLockedScan());
  }

  void setBoardAllows(bool allow) {
    if (allow == _boardAllows) return;
    _boardAllows = allow;
    _apply();
  }

  void _apply() {
    _timer?.cancel();
    _timer = null;
    _wifiTimer?.cancel();
    _wifiTimer = null;
    if (!scanning) {
      _lastFed.clear();
      _lastIngest.clear();
      _stopOwn();
    }
    if (!scanning) {
      _dutyOff?.cancel();
      _dutyOff = null;
    }
    if (scanning) {
      _kick();
      final duty = _duty;
      _timer = duty == null
          ? Timer.periodic(scanEvery, (_) => _refreshScan())
          : Timer.periodic(Duration(milliseconds: duty.every), (_) => _kick());
      if (canScanWifi && radioMask & 0x01 != 0) _wifiStart();
    }
    if (_foxTarget != null && canScanWifi) _wifiStart();
    unawaited(_nanSync(scanning && canScanWifi && radioMask & 0x01 != 0 && !rxOnly));
    unawaited(_syncLockedScan());
    notifyListeners();
  }

  void Function(int peer, List<int> ssi)? onNanOdid;
  bool _nanOn = false;
  StreamSubscription<({int peer, List<int> ssi})>? _nanSub;

  Future<void> _nanSync(bool on) async {
    final cb = onNanOdid;
    if (on == _nanOn || (on && cb == null)) return;
    _nanOn = on;
    if (!on) {
      await _nanSub?.cancel();
      _nanSub = null;
      await NativePhoneScan.nanStop();
      return;
    }
    if (!await Permission.nearbyWifiDevices.isGranted) await Permission.nearbyWifiDevices.request();
    try {
      _nanSub ??= NativePhoneScan.nanResults.listen((r) => cb!(r.peer, r.ssi),
          onError: (Object e) => DebugLog.log('CLASSIFY: NAN Remote ID stream failed: $e'));
      final ok = await NativePhoneScan.nanStart();
      DebugLog.log('CLASSIFY: NAN Remote ID subscribe ${ok ? 'started' : 'unavailable on this phone'}');
    } on PlatformException catch (e) {
      DebugLog.log('CLASSIFY: NAN Remote ID start failed: ${e.message}');
    }
  }

  int radioMask = 0x03;

  void setRadioMask(int mask) {
    if (mask == radioMask) return;
    radioMask = mask;
    if (mask & 0x02 == 0) _stopOwn();
    _apply();
  }

  static const wifiRetry = Duration(seconds: 6);
  static bool get canScanWifi => Platform.isAndroid;
  Timer? _wifiTimer;
  StreamSubscription<List<WiFiAccessPoint>>? _wifiSub;
  DateTime _wifiAt = DateTime.fromMillisecondsSinceEpoch(0);

  void _wifiStart() {
    if (_wifiTimer != null) return;
    _wifiSub ??= WiFiScan.instance.onScannedResultsAvailable.listen(_onWifiResults,
        onError: (Object e) => DebugLog.log('CLASSIFY: phone wifi results failed: $e'));
    _wifiKick();
    _wifiTimer = Timer.periodic(wifiRetry, (_) {
      if (DateTime.now().difference(_wifiAt) >= wifiRetry) _wifiKick();
    });
  }
  void Function(String bssid, String ssid, int rssi, int channel, int authMode)? onWifi;

  static int wifiChannel(int mhz) {
    if (mhz == 2484) return 14;
    if (mhz >= 2412 && mhz < 2484) return (mhz - 2407) ~/ 5;
    if (mhz >= 5955 && mhz <= 7115) return (mhz - 5950) ~/ 5;
    if (mhz >= 5000 && mhz < 5955) return (mhz - 5000) ~/ 5;
    return 0;
  }

  static int wifiAuthMode(String caps) {
    final c = caps.toUpperCase();
    if (c.contains('SUITE-B') || (c.contains('EAP') && c.contains('SHA384'))) return 9;
    if (c.contains('EAP')) return 5;
    if (c.contains('SAE') && c.contains('PSK')) return 7;
    if (c.contains('SAE')) return 6;
    if (c.contains('OWE')) return 8;
    if (c.contains('WPA2') && c.contains('WPA-')) return 4;
    if (c.contains('WPA2') || c.contains('RSN')) return 3;
    if (c.contains('WPA')) return 2;
    if (c.contains('WEP')) return 1;
    return 0;
  }

  Future<void> _wifiKick() async {
    if ((!scanning && _foxTarget == null) || !canScanWifi || rxOnly) return;
    try {
      if (await WiFiScan.instance.canStartScan() == CanStartScan.yes) {
        _wifiAt = DateTime.now();
        await WiFiScan.instance.startScan();
      }
    } on Exception catch (e) {
      DebugLog.log('CLASSIFY: phone wifi scan failed: $e');
    }
  }

  void Function(String bssid, int rssi, int channel, List<int> vendorIe)? onWifiOdid;

  Future<void> _pullWifiOdid() async {
    final cb = onWifiOdid;
    if (cb == null || !Platform.isAndroid || !scanning || radioMask & 0x01 == 0) return;
    try {
      for (final r in await NativePhoneScan.wifiOdid()) {
        cb(MacUtil.normalize(r.bssid), r.rssi, wifiChannel(r.freq), r.ie);
      }
    } on PlatformException catch (e) {
      DebugLog.log('CLASSIFY: wifi Remote ID read failed: ${e.message}');
    }
  }

  void _onWifiResults(List<WiFiAccessPoint> aps) {
    if (_wifiTimer == null) return;
    _wifiKick();
    unawaited(_pullWifiOdid());
    try {
      final now = DateTime.now().millisecondsSinceEpoch;
      final fix = here?.call();
      for (final ap in aps) {
        final mac = MacUtil.normalize(ap.bssid);
        if (mac.isEmpty) continue;
        if (_isFoxTarget(mac)) _foxHit(ap.level, DateTime.now());
        if (!scanning || radioMask & 0x01 == 0) continue;
        final ch = wifiChannel(ap.frequency);
        final auth = wifiAuthMode(ap.capabilities);
        onWifi?.call(mac, ap.ssid, ap.level, ch, auth);
        _out.add(Observation(
          key: 'WIFI:$mac',
          kind: RadioKind.wifi,
          mac: mac,
          name: ap.ssid,
          rssi: ap.level,
          firstSeenMs: now,
          lastSeenMs: now,
          channel: ch,
          authMode: auth,
          hiddenSsid: ap.ssid.trim().isEmpty,
          isAp: true,
          gpsTrail: fix == null ? const [] : [GpsSample(now, fix.lat, fix.lon, ap.level)],
        ));
      }
    } on Exception catch (e) {
      DebugLog.log('CLASSIFY: phone wifi scan failed: $e');
    }
  }

  Future<void> _kick() async {
    if (_linkBusy || !scanning || radioMask & 0x02 == 0 || _nativeOn) return;
    if (FlutterBluePlus.adapterStateNow != BluetoothAdapterState.on) return;
    if (_nativeSupported) {
      _nativeOn = true;
      try {
        final started = await NativePhoneScan.start(rxOnly
            ? NativePhoneScan.modeOpportunistic
            : (_boardLinked ? NativePhoneScan.modeBalanced : NativePhoneScan.modeLowLatency));
        if (started) {
          _lastKick = DateTime.now();
          _ownScan = true;
          _armDutyOff();
          notifyListeners();
          return;
        }
        _nativeOn = false;
        _nativeSupported = false;
      } on Exception catch (e) {
        _nativeOn = false;
        DebugLog.log('CLASSIFY: native phone scan start failed: $e');
        return;
      }
    }
    if (FlutterBluePlus.isScanningNow) return;
    _lastKick = DateTime.now();
    _ownScan = true;
    notifyListeners();
    try {
      final duty = _duty;
      await FlutterBluePlus.startScan(
        timeout: duty == null ? null : Duration(milliseconds: duty.on),
        androidScanMode: rxOnly
            ? AndroidScanMode.opportunistic
            : (_boardLinked ? AndroidScanMode.balanced : AndroidScanMode.lowLatency),
        continuousUpdates: true,
        oneByOne: true,
      );
    } on Exception catch (e) {
      _ownScan = false;
      notifyListeners();
      DebugLog.log('CLASSIFY: phone scan failed: $e');
    }
  }

  static const scanRestartAfter = Duration(minutes: 9);

  void _refreshScan() {
    if (!scanning || _foxTarget != null) return;
    final stale = DateTime.now().difference(_lastKick) >= scanRestartAfter;
    if (_nativeOn) {
      if (stale) {
        _stopOwn();
        _kick();
      }
    } else if (!FlutterBluePlus.isScanningNow) {
      _kick();
    } else if (_ownScan && stale) {
      FlutterBluePlus.stopScan();
    }
  }

  void Function(String mac, String name, int rssi, List<int> adv)? onDetection;
  void Function(String mac, int rssi, List<int> adv)? onOdid;
  final Map<String, int> _lastFed = {};
  static const ingestEvery = Duration(seconds: 5);
  final Map<String, int> _lastIngest = {};

  static List<int> advBytes(AdvertisementData a) {
    final out = <int>[];
    void ad(int type, List<int> payload) {
      if (payload.length > 253) return;
      out..add(payload.length + 1)..add(type)..addAll(payload);
    }
    List<int> le(Guid g) {
      final s = g.str.replaceAll('-', '');
      return [for (var i = s.length - 2; i >= 0; i -= 2) int.parse(s.substring(i, i + 2), radix: 16)];
    }
    int uuidType(List<int> b, int t16, int t32, int t128) =>
        b.length == 2 ? t16 : (b.length == 4 ? t32 : t128);
    if (a.advName.isNotEmpty) ad(0x09, utf8.encode(a.advName));
    for (final u in a.serviceUuids) {
      final b = le(u);
      ad(uuidType(b, 0x03, 0x05, 0x07), b);
    }
    a.manufacturerData.forEach((id, data) => ad(0xFF, [id & 0xFF, (id >> 8) & 0xFF, ...data]));
    a.serviceData.forEach((u, data) {
      final b = le(u);
      ad(uuidType(b, 0x16, 0x20, 0x21), [...b, ...data]);
    });
    final ap = a.appearance;
    if (ap != null) ad(0x19, [ap & 0xFF, (ap >> 8) & 0xFF]);
    return out;
  }

  String? _foxTarget;
  DateTime? _foxSeen;
  Timer? _foxLostTimer;
  void Function(int rssi, int intervalMs)? onFoxRssi;

  bool _isFoxTarget(String id) {
    final fox = _foxTarget;
    if (fox == null) return false;
    if (id.toUpperCase() == fox.toUpperCase()) return true;
    final mac = MacUtil.normalize(id);
    return mac.isNotEmpty && mac == MacUtil.normalize(fox);
  }

  void _foxHit(int rssi, DateTime at) {
    final prev = _foxSeen;
    if (prev != null && !at.isAfter(prev)) return;
    _foxSeen = at;
    onFoxRssi?.call(rssi, prev == null ? 1 : at.difference(prev).inMilliseconds.clamp(1, 60000));
  }

  void setFoxTarget(String? id) {
    if (id == _foxTarget) return;
    _foxTarget = id;
    _foxSeen = null;
    _foxLostTimer?.cancel();
    _foxLostTimer = null;
    if (id == null) {
      if (FlutterBluePlus.isScanningNow) FlutterBluePlus.stopScan();
      _apply();
      return;
    }
    _timer?.cancel();
    _timer = null;
    _dutyOff?.cancel();
    _dutyOff = null;
    _foxLostTimer = Timer.periodic(const Duration(seconds: 2), (_) {
      final seen = _foxSeen;
      if (seen != null && DateTime.now().difference(seen) > const Duration(seconds: 10)) {
        onFoxRssi?.call(-100, 0);
      }
    });
    if (canScanWifi) _wifiStart();
    _foxScan();
    unawaited(_syncLockedScan());
  }

  bool _foxStarting = false;

  Future<void> _foxScan() async {
    if (_foxTarget == null || _foxStarting) return;
    if (FlutterBluePlus.adapterStateNow != BluetoothAdapterState.on) return;
    _foxStarting = true;
    try {
      if (FlutterBluePlus.isScanningNow) await FlutterBluePlus.stopScan();
      if (_foxTarget == null) return;
      _ownScan = true;
      notifyListeners();
      await FlutterBluePlus.startScan(
        continuousUpdates: true,
        androidScanMode: rxOnly ? AndroidScanMode.opportunistic : AndroidScanMode.lowLatency,
      );
    } on Exception catch (e) {
      _ownScan = false;
      notifyListeners();
      DebugLog.log('CLASSIFY: phone foxhunt scan failed: $e');
    } finally {
      _foxStarting = false;
    }
  }

  void _onResults(List<ScanResult> results) {
    if (_foxTarget != null) {
      for (final r in results) {
        if (_isFoxTarget(r.device.remoteId.toString())) _foxHit(r.rssi, r.timeStamp);
      }
    }
    if (!scanning || radioMask & 0x02 == 0) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    final fix = here?.call();
    for (final r in results) {
      final id = r.device.remoteId.toString();
      final isMac = !Platform.isIOS && !Platform.isMacOS;
      final mac = isMac ? MacUtil.normalize(id) : '';
      final adv = r.advertisementData;
      final odid = onOdid;
      if (odid != null && adv.serviceData.isNotEmpty) odid(isMac ? mac : id, r.rssi, advBytes(adv));
      final feed = onDetection;
      if (feed != null) {
        final last = _lastFed[id];
        if (last == null || now - last >= scanEvery.inMilliseconds) {
          _lastFed[id] = now;
          feed(isMac ? mac : id,
              adv.advName.isNotEmpty ? adv.advName : r.device.platformName,
              r.rssi, advBytes(adv));
        }
      }
      final lastIn = _lastIngest[id];
      if (lastIn != null && now - lastIn < ingestEvery.inMilliseconds) continue;
      _lastIngest[id] = now;
      _out.add(Observation(
        key: 'BLE:${isMac ? mac : id}',
        kind: RadioKind.ble,
        mac: mac,
        name: adv.advName.isNotEmpty ? adv.advName : r.device.platformName,
        rssi: r.rssi,
        firstSeenMs: now,
        lastSeenMs: now,
        serviceUuids: [for (final u in adv.serviceUuids) u.str128.toUpperCase()],
        mfgRecords: [
          for (final e in adv.manufacturerData.entries) MfgRecord(e.key, _hex(e.value)),
        ],
        serviceData: [
          for (final e in adv.serviceData.entries) ServiceDataRecord(e.key.str128.toUpperCase(), _hex(e.value)),
        ],
        appearance: adv.appearance,
        gpsTrail: fix == null ? const [] : [GpsSample(now, fix.lat, fix.lon, r.rssi)],
        iosConnectable: Platform.isIOS && adv.connectable && !ownBoard(id),
      ));
      if (canProbe && _rxOnlyKnown && !rxOnly && probeCandidate(r, ownBoard: ownBoard(id))) _probe(id, now, r.rssi);
    }
  }

  static bool get canProbe => Platform.isIOS;
  static const probeRssiFloor = -80;
  static const probeGap = Duration(seconds: 2);
  static const probeConnectTimeout = Duration(seconds: 5);
  static const _probedCap = 2000;
  final Set<String> _probed = {};
  bool _probing = false;
  int _lastProbeMs = 0;
  BluetoothDevice? _probeDev;
  bool _rxOnlyKnown = false;
  bool rxOnly = false;

  void setRxOnly(bool? on) {
    if (on == null || (_rxOnlyKnown && on == rxOnly)) return;
    _rxOnlyKnown = true;
    rxOnly = on;
    final probing = _probeDev;
    if (on && probing != null) {
      probing.disconnect(queue: false).catchError((Object e) => DebugLog.log('CLASSIFY: probe abort failed: $e'));
    }
    if (_ownScan) _stopOwn();
    if (_foxTarget != null) {
      _foxScan();
    } else {
      _apply();
    }
  }

  bool Function(String id) isOwnBoard = (_) => false;

  bool ownBoard(String id) => isOwnBoard(id.toUpperCase());

  static bool probeCandidate(ScanResult r, {required bool ownBoard}) =>
      !ownBoard && _hiddenAdvert(r) && r.rssi >= probeRssiFloor;

  static bool _hiddenAdvert(ScanResult r) {
    final a = r.advertisementData;
    return a.connectable &&
        a.serviceUuids.isEmpty &&
        a.serviceData.isEmpty &&
        a.manufacturerData.isEmpty;
  }

  Future<void> _probe(String id, int now, int rssi) async {
    if (_probing || rxOnly || _linkBusy || _foxTarget != null || !scanning || _probed.contains(id)) return;
    final up = id.toUpperCase();
    if (ownBoard(id) || FlutterBluePlus.connectedDevices.any((d) => d.remoteId.str.toUpperCase() == up)) return;
    if (now - _lastProbeMs < probeGap.inMilliseconds) return;
    _probing = true;
    _lastProbeMs = now;
    if (_probed.length >= _probedCap) _probed.remove(_probed.first);
    _probed.add(id);
    final dev = BluetoothDevice.fromId(id);
    _probeDev = dev;
    final services = <String>[];
    var model = '';
    var disModel = '';
    Future<String> readText(BluetoothCharacteristic c) async =>
        utf8.decode(await c.read(timeout: 3), allowMalformed: true).replaceAll('\u0000', '').trim();
    try {
      await dev.connect(timeout: probeConnectTimeout, mtu: null);
      final list = await dev.discoverServices(subscribeToServicesChanged: false, timeout: 8);
      services.addAll([for (final s in list) s.serviceUuid.str128.toUpperCase()]);
      for (final s in list) {
        final su = uuidAliases(s.serviceUuid.str128);
        final want = su.contains(gattFindMyInfoService)
            ? gattFindMyNameChar
            : su.contains(gattDeviceInfoService)
                ? gattModelNumberChar
                : null;
        if (want == null) continue;
        for (final c in s.characteristics) {
          if (!uuidAliases(c.characteristicUuid.str128).contains(want) || !c.properties.read) continue;
          try {
            if (want == gattFindMyNameChar) {
              model = await readText(c);
            } else {
              disModel = await readText(c);
            }
          } on Exception catch (e) {
            DebugLog.log('CLASSIFY: gatt probe $id read $want failed: $e');
          }
        }
      }
      if (model.isEmpty) model = disModel;
      DebugLog.log('CLASSIFY: gatt probe $id services=${services.length} model=${model.isEmpty ? '-' : model}');
    } on Exception catch (e) {
      DebugLog.log('CLASSIFY: gatt probe $id failed: $e');
    } finally {
      try {
        await dev.disconnect(queue: false);
      } on Exception catch (e) {
        DebugLog.log('CLASSIFY: gatt probe $id disconnect failed: $e');
      }
      _probing = false;
      _probeDev = null;
    }
    if (services.isEmpty || !scanning || rxOnly) return;
    final at = DateTime.now().millisecondsSinceEpoch;
    _out.add(Observation(
      key: 'BLE:$id',
      kind: RadioKind.ble,
      mac: '',
      rssi: rssi,
      firstSeenMs: at,
      lastSeenMs: at,
      iosConnectable: true,
      gattServices: services,
      gattModel: model,
    ));
  }

  static String _hex(List<int> b) => b.map((x) => x.toRadixString(16).padLeft(2, '0')).join().toUpperCase();

  @override
  void dispose() {
    _timer?.cancel();
    _dutyOff?.cancel();
    _wifiTimer?.cancel();
    _wifiSub?.cancel();
    _nanSub?.cancel();
    _foxLostTimer?.cancel();
    _sub?.cancel();
    _nativeSub?.cancel();
    _lockSub?.cancel();
    if (_lockedScanOn) unawaited(NativePhoneScan.stop());
    _adapterSub?.cancel();
    _busySub?.cancel();
    _out.close();
    super.dispose();
  }
}

class ClassifiedDevice {
  final Observation obs;
  final List<Signature> signatures;
  final Set<String> sources;
  final String? vendor;
  final String? baseVendor;
  final Guess? kin;
  final int? prevSeenMs;
  ClassifiedDevice(this.obs, this.signatures, this.sources,
      {this.vendor, this.baseVendor, this.kin, this.prevSeenMs});

  List<String> get signatureNames => [for (final s in signatures) s.name];
  late final Guess ownGuess = DeviceExplain.guess(obs, signatureNames, vendor: vendor, baseVendor: baseVendor);
  late final Guess guess = () {
    final own = ownGuess;
    final k = kin;
    return k != null && (own.confidence == Confidence.low || DeviceExplain.isGeneric(own)) ? k : own;
  }();
  late final SignatureClass? primaryClass = obs.key.startsWith('$zigbeeKeyPrefix:')
      ? SignatureClass.ieee802154
      : signatures.isNotEmpty && !(SignatureEngine.brandRows.contains(signatures.first.id) && bucketClass.containsKey(guess.bucket))
          ? signatures.first.kind
          : bucketClass[guess.bucket] ?? (obs.isAp ? SignatureClass.isp : null);

  static const bucketClass = <String, SignatureClass>{
    'ap': SignatureClass.isp,
    'router': SignatureClass.isp,
    'network': SignatureClass.isp,
    'isp': SignatureClass.isp,
    'hotspot': SignatureClass.isp,
    'mesh': SignatureClass.mesh,
    'audio': SignatureClass.audio,
    'audio-personal': SignatureClass.audio,
    'audio-speaker': SignatureClass.audio,
    'speaker': SignatureClass.audio,
    'tv': SignatureClass.home,
    'console': SignatureClass.home,
    'home': SignatureClass.home,
    'light': SignatureClass.home,
    'fan': SignatureClass.home,
    'garage': SignatureClass.home,
    'sensor': SignatureClass.home,
    'iot': SignatureClass.home,
    'iot-module': SignatureClass.home,
    'thermostat': SignatureClass.thermostat,
    'wearable': SignatureClass.wearable,
    'watch': SignatureClass.wearable,
    'bodyworn': SignatureClass.wearable,
    'glasses': SignatureClass.glasses,
    'health': SignatureClass.health,
    'camera': SignatureClass.camera,
    'lock': SignatureClass.lock,
    'access': SignatureClass.lock,
    'vehicle': SignatureClass.vehicle,
    'drone': SignatureClass.drone,
    'aircraft': SignatureClass.drone,
    'tag': SignatureClass.finder,
    'beacon': SignatureClass.beacon,
    'signage': SignatureClass.signage,
    'phone': SignatureClass.phone,
    'computer': SignatureClass.phone,
    'hid': SignatureClass.phone,
    'law-enforcement': SignatureClass.lawEnforcement,
    'pentest': SignatureClass.hacking,
    'hacking': SignatureClass.hacking,
    'printer': SignatureClass.other,
    'pos': SignatureClass.other,
    'industrial': SignatureClass.other,
    'radio': SignatureClass.other,
  };
}

class DeviceRegistry extends ChangeNotifier {
  static const catalogAsset = 'assets/fieldwatch-signatures-v2.json';
  static const _trailCap = 48;

  DeviceRegistry({SignatureEngine? engine, this.vendorOf}) : _engine = engine, _base = engine?.signatures;

  List<Signature>? _base;
  List<Signature> _user = const [];

  void setExtraSignatures(List<Signature> extra) {
    if (listEquals(extra, _user)) return;
    _user = List.unmodifiable(extra);
    final base = _base;
    if (base == null) return;
    final engine = SignatureEngine([...base, ..._user]);
    _engine = engine;
    for (final e in _devices.entries.toList()) {
      final d = e.value;
      _devices[e.key] = _withKin(ClassifiedDevice(
        d.obs,
        {...engine.match(d.obs), ...d.signatures.where((s) => s.cluster)}.toList(),
        d.sources,
        vendor: d.vendor,
        baseVendor: d.baseVendor,
      ));
    }
    _dirty = true;
    _rev++;
    notifyListeners();
  }

  final String? Function(String mac)? vendorOf;
  void Function(ClassifiedDevice)? onClassified;
  void Function(Observation o, String Function() vendor, GpsSample? at)? onAp;
  void Function(FloodNotice notice)? onBeaconFlood;

  SignatureEngine? _engine;
  final _devices = <String, ClassifiedDevice>{};
  final _recent = <String, Observation>{};
  final _subs =<StreamSubscription<Observation>>[];
  final _sources = <ObservationSource>[];
  final pairingFlood = PairingFlood();
  final beaconFlood = BeaconFlood();
  final kinIndex = KinIndex();
  final _smartTagKeys = <String, String>{};
  int Function() rearmGapMs = () => alertRearmSeconds * 1000;
  final _path = <GpsSample>[];
  Timer? _tick;
  bool _dirty = false;
  int _rev = 0;

  Iterable<ClassifiedDevice> get devices => _devices.values;
  int get count => _devices.length;
  int get rev => _rev;
  bool get ready => _engine != null;

  List<String> get lockedScanServices => {
        ...?_engine?.serviceUuidFilter,
        for (final id in BtSigRegistry.memberUuids.keys) id.toRadixString(16).padLeft(4, '0').toUpperCase(),
      }.toList();
  List<GpsSample> get path => List.unmodifiable(_path);

  Future<void> loadCatalog() async {
    if (_engine != null) return;
    try {
      final base = Signature.parseCatalog(await rootBundle.loadString(catalogAsset));
      _base = base;
      _engine = SignatureEngine([...base, ..._user]);
      BtSigRegistry.load(
        await rootBundle.loadString(BtSigRegistry.companyAsset),
        await rootBundle.loadString(BtSigRegistry.memberAsset),
      );
      VendorClass.loadTable([for (final a in VendorClass.tableAssets) await rootBundle.loadString(a)]);
      FastPairModels.load(await rootBundle.loadString(FastPairModels.asset));
      DebugLog.log('CLASSIFY: catalog ${_engine!.signatures.length} signatures, '
          'SIG ${BtSigRegistry.companies.length} companies / ${BtSigRegistry.memberUuids.length} member UUIDs');
      notifyListeners();
    } on Exception catch (e) {
      DebugLog.log('CLASSIFY: catalog load failed: $e');
    }
  }

  void attach(ObservationSource source) {
    _sources.add(source);
    _subs.add(source.observations.listen((o) => ingest(o, source: source.name)));
    _tick ??= Timer.periodic(const Duration(seconds: 1), (_) => _onTick());
  }

  void recordPhoneFix(double lat, double lon, int atMs) {
    if (_path.isNotEmpty) {
      final last = _path.last;
      if (geoMeters(last.lat, last.lon, lat, lon) < 8) return;
    }
    _path.add(GpsSample(atMs, lat, lon));
    if (_path.length > 500) _path.removeRange(0, _path.length - 500);
  }

  final _pendingModels = <String, String>{};

  static Observation _withModel(Observation o, String model) => o.merge(Observation(
        key: o.key,
        kind: o.kind,
        mac: o.mac,
        rssi: o.rssi,
        firstSeenMs: o.firstSeenMs,
        lastSeenMs: o.lastSeenMs,
        hiddenSsid: o.hiddenSsid,
        gattModel: model,
      ));

  void applyModel(String mac, String model) {
    final key = 'BLE:${MacUtil.normalize(mac)}';
    final prev = _devices[key];
    if (prev == null) {
      if (_pendingModels.length >= 64) _pendingModels.remove(_pendingModels.keys.first);
      _pendingModels[key] = model;
      return;
    }
    if (prev.obs.gattModel == model) return;
    ingest(_withModel(prev.obs, model), source: 'esp32');
  }

  void ingest(Observation o, {String source = ''}) {
    final pending = _pendingModels.remove(o.key);
    if (pending != null && o.gattModel.isEmpty) o = _withModel(o, pending);
    final now = o.lastSeenMs;
    final prev = _devices[o.key];
    pairingFlood.consider(o, now);
    beaconFlood.consider(o, now, () => vendorOf?.call(o.mac) == null && _baseVendor(o) == null);
    var trail = prev?.obs.gpsTrail ?? _smartTagTrail(o) ?? const <GpsSample>[];
    for (final s in o.gpsTrail) {
      trail = appendTrail(trail, s, _trailCap);
    }
    final merged = (prev == null ? o : prev.obs.merge(o)).withTrail(trail);
    if (o.isAp && o.name.isNotEmpty) {
      onAp?.call(o, () => vendorOf?.call(o.mac) ?? _baseVendor(o) ?? '',
          o.gpsTrail.isNotEmpty ? o.gpsTrail.last : (_path.isEmpty ? null : _path.last));
    }
    final engine = _engine;
    final sigs = [
      ...?engine?.match(merged),
      if (engine != null && engine.hasClusters)
        ...engine.clusterMatch(merged, _recent.values, now),
    ];
    if (engine != null && engine.hasClusters) {
      _recent.remove(o.key);
      _recent[o.key] = merged;
      final cutoff = now - engine.clusterWindowMs;
      while (_recent.isNotEmpty && _recent.values.first.lastSeenMs < cutoff) {
        _recent.remove(_recent.keys.first);
      }
    }
    final dev = _withKin(ClassifiedDevice(
      merged,
      sigs,
      {...?prev?.sources, if (source.isNotEmpty) source},
      vendor: prev?.vendor ?? (merged.mac.isEmpty ? null : vendorOf?.call(merged.mac)),
      baseVendor: prev?.baseVendor ?? _baseVendor(merged),
      prevSeenMs: prev?.obs.lastSeenMs,
    ));
    _devices[o.key] = dev;
    if (prev == null ||
        now - prev.obs.lastSeenMs > rearmGapMs() ||
        prev.signatures.length != sigs.length ||
        prev.obs.mfgRecords.length != merged.mfgRecords.length ||
        prev.obs.serviceUuids.length != merged.serviceUuids.length ||
        prev.obs.gattServices.length != merged.gattServices.length ||
        prev.obs.gattModel != merged.gattModel ||
        prev.obs.detectorMethod != merged.detectorMethod) {
      onClassified?.call(dev);
    }
    _dirty = true;
    _rev++;
  }

  int evidenceOf(ClassifiedDevice d, Signature s) => _engine?.evidenceOf(s, d.obs) ?? 0;

  /// Classify one detection for the detail view; live entry if present, else on the fly. No state change.
  ClassifiedDevice explain(Detection d) {
    final o = observationFromDetection(d);
    final live = _devices[o.key];
    if (live != null) return live;
    final engine = _engine;
    final sigs = <Signature>[...?engine?.match(o)];
    return _withKin(ClassifiedDevice(
      o,
      sigs,
      const {},
      vendor: o.mac.isEmpty ? null : vendorOf?.call(o.mac),
      baseVendor: _baseVendor(o),
    ));
  }

  List<GpsSample>? _smartTagTrail(Observation o) {
    final tag = SmartTagAdv.of(o);
    if (tag == null || !tag.separated) return null;
    final before = _smartTagKeys[tag.privacyId];
    if (_smartTagKeys.length >= 512 && before == null) _smartTagKeys.remove(_smartTagKeys.keys.first);
    _smartTagKeys[tag.privacyId] = o.key;
    if (before == null || before == o.key) return null;
    final old = _devices[before]?.obs.gpsTrail;
    return old == null || old.isEmpty ? null : old;
  }

  ClassifiedDevice _withKin(ClassifiedDevice base) {
    final o = base.obs;
    if (o.kind != RadioKind.ble) return base;
    kinIndex.learn(o, base.ownGuess);
    final kin = kinIndex.lookup(o);
    return kin == null
        ? base
        : ClassifiedDevice(o, base.signatures, base.sources,
            vendor: base.vendor, baseVendor: base.baseVendor, kin: kin, prevSeenMs: base.prevSeenMs);
  }

  String? _baseVendor(Observation o) {
    if (!o.isAp || !o.randomized) return null;
    final u = MacUtil.wifiOui24Universal(o.mac);
    return u == null ? null : vendorOf?.call(u + hexOnly(o.mac).substring(6));
  }

  static List<GpsSample> appendTrail(List<GpsSample> trail, GpsSample s, int cap) {
    if (trail.isNotEmpty) {
      final last = trail.last;
      final d = geoMeters(last.lat, last.lon, s.lat, s.lon);
      if (d < 8.0) return trail;
      if (d < 18.0 && s.atMs - last.atMs < 30000) return trail;
    }
    final next = [...trail, s];
    if (next.length <= cap) return next;
    final lastIdx = next.length - 1;
    final out = <GpsSample>[];
    for (var i = 0; i < cap; i++) {
      final p = next[(i * lastIdx) ~/ (cap - 1)];
      if (out.isEmpty || out.last.atMs != p.atMs) out.add(p);
    }
    if (out.last.atMs != next.last.atMs) out.add(next.last);
    return out;
  }

  void _onTick() {
    final had = pairingFlood.notice;
    final hadBeacon = beaconFlood.notice;
    final now = DateTime.now().millisecondsSinceEpoch;
    pairingFlood.tick(now);
    beaconFlood.tick(now);
    final beacon = beaconFlood.notice;
    if (hadBeacon == null && beacon != null) onBeaconFlood?.call(beacon);
    if (_dirty || !identical(had, pairingFlood.notice) || !identical(hadBeacon, beaconFlood.notice)) {
      _dirty = false;
      notifyListeners();
    }
  }

  ClassifiedDevice? deviceFor(Detection d) =>
      _devices['${d.isBleDetection ? 'BLE' : 'WIFI'}:${MacUtil.normalize(d.macAddress)}'];

  bool withYou(ClassifiedDevice d) =>
      CoTravel.withYou(d.obs, CoTravelCtx.of(_path), DateTime.now().millisecondsSinceEpoch);

  TrackerKind? trackerKind(ClassifiedDevice d) => TrackerMatch.kind(d.obs, d.signatureNames);

  void clear() {
    _devices.clear();
    _recent.clear();
    kinIndex.clear();
    _rev++;
    notifyListeners();
  }

  @override
  void dispose() {
    _tick?.cancel();
    for (final s in _subs) {
      s.cancel();
    }
    for (final s in _sources) {
      s.dispose();
    }
    super.dispose();
  }
}

final ChangeNotifierProvider<PhoneBleSource> phoneBleSourceProvider = ChangeNotifierProvider<PhoneBleSource>((ref) {
  final gps = ref.read(gpsProvider);
  final src = PhoneBleSource(here: () {
    final p = gps.recentPosition();
    return p == null ? null : GpsSample(0, p.latitude, p.longitude);
  });
  src.onDetection = ref.read(bleManagerProvider).addPhoneDetection;
  src.onOdid = ref.read(bleManagerProvider).addPhoneOdid;
  src.onWifiOdid = ref.read(bleManagerProvider).addPhoneWifiOdid;
  src.onNanOdid = ref.read(bleManagerProvider).addPhoneNanOdid;
  src.onWifi = ref.read(bleManagerProvider).addPhoneWifiDetection;
  src.onFoxRssi = ref.read(bleManagerProvider).addPhoneFoxRssi;
  src.lockedServices = () => ref.read(deviceRegistryProvider).lockedScanServices;
  src.setRxOnly(ref.read(rxOnlyProvider));
  ref.listen<bool?>(rxOnlyProvider, (_, on) => src.setRxOnly(on));
  final ble = ref.read(bleManagerProvider);
  var paired = <String>{};
  void loadPaired() => BleManager.pairedBoards()
      .then((l) => paired = {for (final b in l) b.id.toUpperCase()})
      .catchError((Object e) {
        DebugLog.log('CLASSIFY: paired board list failed: $e');
        return paired;
      });
  loadPaired();
  src.isOwnBoard = (id) => paired.contains(id) || ble.connectedDeviceId?.toUpperCase() == id;
  src.setLinkBusy(ble.phoneScanMustYield);
  final linkSub = ble.connectionState.listen((_) {
    src.setLinkBusy(ble.phoneScanMustYield);
    loadPaired();
  });
  ref.onDispose(linkSub.cancel);
  ref.read(wardriveProvider).recordsWithoutBoard = () =>
      src.scanning || ref.read(wifiAdapterControllerProvider).state == WifiAdapterState.running;
  bool sessionRunning() => ref.read(wardriveProvider).state == WardriveState.running;
  bool boardAllows(AppState s) =>
      sessionRunning() || (s.isConnected && s.activeEngines != 0) || s.phoneEngines.isNotEmpty;
  void sync(AppState s) {
    final wd = ref.read(wardriveProvider);
    if (!sessionRunning() && s.phoneEngines.isNotEmpty) src.setRadioMask(0x03);
    src.setDuty(s.isConnected ? (on: wd.bleScanDuration, every: wd.bleScanInterval) : null);
    src.setBoardLinked(s.isConnected);
    src.setBoardAllows(boardAllows(s));
    src.setZoneHold(sessionRunning() && wd.inExclusion);
    src.setFoxTarget(s.foxhuntViaPhone ? s.foxhunterTarget : null);
  }
  sync(ref.read(appStateProvider));
  ref.listen<AppState>(appStateProvider, (_, s) => sync(s));
  ref.listen<WardriveController>(wardriveProvider, (_, _) => sync(ref.read(appStateProvider)));
  var wasScanning = false;
  src.addListener(() {
    if (src.scanning && !wasScanning) {
      gps.start().catchError((Object e) {
        DebugLog.log('GPS: start failed from phone scan: $e');
        return false;
      });
    }
    wasScanning = src.scanning;
  });
  return src;
});

final deviceRegistryProvider = ChangeNotifierProvider<DeviceRegistry>((ref) {
  final oui = ref.read(ouiLookupProvider);
  final notif = ref.read(notificationServiceProvider);
  final db = ref.read(databaseProvider);
  final gpsFix = ref.read(gpsProvider);
  final ignore = ref.read(ignoreListProvider);
  final geofence = ref.read(geofenceFilterProvider);
  final reg = DeviceRegistry(vendorOf: oui.lookup)
    ..rearmGapMs = (() => notif.cooldownSeconds * 1000)
    ..onClassified = (d) {
      final trail = d.obs.gpsTrail;
      final pos = gpsFix.lastPosition;
      if (ignore.shouldSuppress(mac: d.obs.mac, ssid: d.obs.name, isBle: d.obs.kind == RadioKind.ble) ||
          geofence.isExcludedNullable(
            trail.isNotEmpty ? trail.last.lat : pos?.latitude,
            trail.isNotEmpty ? trail.last.lon : pos?.longitude,
          )) {
        return;
      }
      if (!notif.onClassified(d, prevSeenMs: d.prevSeenMs)) return;
      final alert = classAlertOf(d, notif.classAlerts, flock: notif.flockEnabled, sigMask: notif.detectorSigMask());
      if (alert == null) return;
      final mac = d.obs.mac.isNotEmpty ? d.obs.mac.toUpperCase() : d.obs.key;
      final now = DateTime.now().millisecondsSinceEpoch;
      final (title, reason, _)= NotificationService.classNotificationText(d, alert);
      db.insertClassAlert(
        macAddress: mac,
        deviceName: d.obs.name,
        alertClass: alert.kind,
        title: title,
        reason: reason,
        isBle: d.obs.kind == RadioKind.ble,
        rssi: d.obs.rssi,
        channel: d.obs.channel,
        alertedAt: now,
        latitude: trail.isNotEmpty ? trail.last.lat : pos?.latitude,
        longitude: trail.isNotEmpty ? trail.last.lon : pos?.longitude,
        sessionId: ref.read(alertSessionIdProvider)(),
      ).then((_) => ref.read(alertsFeedProvider).changed())
          .catchError((Object e) => DebugLog.log('CLASSIFY: alert log failed: $e'));
    };
  final trusted = ref.read(trustedNetworksProvider);
  final logAlert = ref.read(watchAlertLogProvider);
  reg.onAp = (o, vendor, at) {
    if (!trusted.isTrusted(o.name)) return;
    final mac = MacUtil.normalize(o.mac);
    final reasons = trusted.check(
      o.name,
      TrustedSighting(mac, vendor(), o.authMode, at?.lat, at?.lon),
      DateTime.now().millisecondsSinceEpoch,
    );
    if (reasons == null) return;
    logAlert(
      kind: 'trusted_network',
      title: 'Possible evil twin of "${o.name}"',
      reason: reasons.join(', '),
      subject: mac,
      name: o.name,
      body: 'Access point $mac · ${o.rssi} dBm',
      rssi: o.rssi,
      channel: o.channel,
      lat: at?.lat,
      lon: at?.lon,
    );
  };
  reg.onBeaconFlood = (n) => logAlert(
        kind: 'beacon_flood',
        title: 'Wi-Fi beacon flood',
        reason: n.families.isEmpty ? n.line() : '${n.line()} · ${n.families.join(', ')}',
        subject: 'BEACON FLOOD ${n.families.isEmpty ? '' : n.families.first}'.trim(),
        rssi: n.medianRssi ?? 0,
      );
  reg.beaconFlood.enabled = ref.read(detectorSigMaskProvider) & sigBeaconFlood != 0;
  ref.listen(detectorSigMaskProvider, (_, mask) => reg.beaconFlood.enabled = mask & sigBeaconFlood != 0);
  void applyExtra() => reg.setExtraSignatures(
        [...ref.read(signatureSetsProvider).signatures, ...ref.read(userSignaturesProvider).items],
      );
  applyExtra();
  ref.listen(userSignaturesProvider, (_, _) => applyExtra());
  ref.listen(signatureSetsProvider, (_, _) => applyExtra());
  reg.loadCatalog();
  reg.attach(EspDetectionSource(ref.read(bleManagerProvider).detections));
  reg.attach(ref.read(phoneBleSourceProvider));
  final modelSub = ref.read(bleManagerProvider).deviceModels.listen((m) => reg.applyModel(m.mac, m.model));
  ref.onDispose(modelSub.cancel);
  final gps = ref.read(gpsProvider);
  final sub = gps.positionStream.listen((p) {
    final now = DateTime.now().millisecondsSinceEpoch;
    reg.recordPhoneFix(p.latitude, p.longitude, now);
    reg.pairingFlood.setSpeed(p.speed, now);
  });
  ref.onDispose(sub.cancel);
  return reg;
});
