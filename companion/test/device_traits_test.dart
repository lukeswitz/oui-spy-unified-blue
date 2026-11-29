// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

import 'package:flutter_test/flutter_test.dart';
import 'package:oui_spy/core/classify/device_registry.dart';
import 'package:oui_spy/core/classify/device_traits.dart';
import 'package:oui_spy/core/classify/observation.dart';
import 'package:oui_spy/core/classify/signature_engine.dart';

ClassifiedDevice _dev(Observation o, {String? vendor}) => ClassifiedDevice(o, const [], const {'esp32'}, vendor: vendor);

Observation _ble(String mac, {String name = '', List<String> uuids = const [], List<MfgRecord> mfg = const []}) =>
    Observation(key: 'BLE:$mac', kind: RadioKind.ble, mac: mac, name: name, serviceUuids: uuids, mfgRecords: mfg, lastSeenMs: 1);

void main() {
  test('a fixed-address BLE device offers service, company, name and address traits', () {
    final d = _dev(
      _ble('00:11:22:33:44:55', name: 'Zyx-01', uuids: const ['FFE0'], mfg: const [MfgRecord(0x0A12, '0102')]),
      vendor: 'Acme',
    );
    final traits = DeviceTraits.of(d);
    expect([for (final t in traits) t.label], [
      'Bluetooth service',
      'Company data',
      'Bluetooth company',
      'Name starts with',
      'Name is',
      'Vendor prefix',
      'Exact address',
    ]);
    final byLabel = {for (final t in traits) t.label: t};
    expect(byLabel['Name starts with']!.rule.text, 'Zyx-*');
    expect(byLabel['Company data']!.rule.dataPrefixHex, '01');
    expect(byLabel['Vendor prefix']!.rule.text, '00:11:22');
    expect(byLabel['Exact address']!.rule.text, '00:11:22:33:44:55');
    expect(DeviceTraits.defaults(traits).single.label, 'Bluetooth service');
  });

  test('a random address gives no address traits; Apple company is broad', () {
    final traits = DeviceTraits.of(_dev(_ble('02:00:00:00:00:01', mfg: const [MfgRecord(0x004C, '1005')])));
    expect([for (final t in traits) (t.label, t.strength)], [
      ('Company data', TraitStrength.medium),
      ('Bluetooth company', TraitStrength.weak),
    ]);
    expect(DeviceTraits.defaults(traits).single.label, 'Company data');
  });

  test('a device with nothing to match has no traits', () {
    expect(DeviceTraits.of(_dev(_ble('02:00:00:00:00:01'))), isEmpty);
  });

  test('count follows Any and All', () {
    final devices = [
      for (var n = 1; n <= 3; n++) _dev(_ble('02:00:00:00:00:0$n', name: 'Zyx-0$n', mfg: n == 1 ? const [MfgRecord(0x0A12, '01')] : const [])),
      _dev(_ble('02:00:00:00:00:09', name: 'Other', mfg: const [MfgRecord(0x0A12, '01')])),
    ];
    final traits = DeviceTraits.of(devices.first);
    final name = traits.firstWhere((t) => t.label == 'Name starts with');
    final company = traits.firstWhere((t) => t.label == 'Bluetooth company');
    Signature sig(List<DeviceTrait> p, {required bool all}) =>
        DeviceTraits.build(name: 'Zyx', kind: SignatureClass.other, picked: p, matchAll: all, alert: false);
    expect(DeviceTraits.countMatches(sig([name], all: false), devices), 3);
    expect(DeviceTraits.countMatches(sig([company], all: false), devices), 2);
    expect(DeviceTraits.countMatches(sig([name, company], all: false), devices), 4);
    expect(DeviceTraits.countMatches(sig([name, company], all: true), devices), 1);
    expect(DeviceTraits.countMatches(sig(const [], all: false), devices), 0);
  });
}
