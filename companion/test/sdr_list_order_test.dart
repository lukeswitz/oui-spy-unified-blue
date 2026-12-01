// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

import 'package:flutter_test/flutter_test.dart';
import 'package:oui_spy/core/link/sdr.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  SdrFrame meter(String id) =>
      SdrFrame(detection: SdrDetection(kind: 'rtl433', fields: {'model': 'ERT-SCM', 'id': id}));

  test('a repeat frame updates a device in place; only a new device goes to the top', () {
    final c = SdrController(gps: () => null);
    for (final id in ['1', '1', '2', '2']) {
      c.injectFrame(meter(id));
    }
    expect([for (final d in c.detections) d.fields['id']], ['2', '1']);
    c.injectFrame(meter('1'));
    c.injectFrame(meter('1'));
    expect([for (final d in c.detections) d.fields['id']], ['2', '1']);
    expect(c.detections.last.fields['count'], 3);
    c.injectFrame(meter('3'));
    c.injectFrame(meter('3'));
    expect([for (final d in c.detections) d.fields['id']], ['3', '2', '1']);
    c.dispose();
  });
}
