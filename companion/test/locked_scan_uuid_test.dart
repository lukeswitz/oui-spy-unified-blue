// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

import 'dart:io';

import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:oui_spy/core/classify/observation.dart';
import 'package:oui_spy/core/classify/signature_engine.dart';

void main() {
  test('scan filter UUIDs use the forms CBUUID accepts', () {
    expect(scanFilterUuid('feaa'), 'FEAA');
    expect(scanFilterUuid('0xFFFA'), isNull);
    expect(scanFilterUuid('0000FD5A-0000-1000-8000-00805F9B34FB'), 'FD5A');
    expect(scanFilterUuid('12345678'), '12345678');
    expect(scanFilterUuid('00001523-1212-EFDE-1523-785FEABCD123'), '00001523-1212-EFDE-1523-785FEABCD123');
    expect(scanFilterUuid('000015231212EFDE1523785FEABCD123'), '00001523-1212-EFDE-1523-785FEABCD123');
    expect(scanFilterUuid('FEA'), isNull);
    expect(scanFilterUuid('GHIJ'), isNull);
  });

  test('catalog service UUIDs all become valid scan filters', () {
    final engine = SignatureEngine(Signature.parseCatalog(File('assets/fieldwatch-signatures-v2.json').readAsStringSync()));
    final f = engine.serviceUuidFilter;
    expect(f, contains('FFFA'));
    expect(f.length, greaterThan(100));
    for (final u in f) {
      expect(() => Guid(u), returnsNormally, reason: u);
      expect(u.length == 4 || u.length == 8 || u.length == 36, isTrue, reason: u);
    }
  });
}
