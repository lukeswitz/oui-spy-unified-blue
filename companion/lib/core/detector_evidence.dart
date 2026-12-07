// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

const int evMacPrefix = 0x01;
const int evCompanyId = 0x02;
const int evService = 0x04;
const int evName = 0x08;
const int evFullMac = 0x10;
const int evBehavior = 0x20;
const int evPayload = 0x40;

String? detectorEvidenceLabel(int ev, {required bool wifi}) {
  if (ev == 0) return null;
  final parts = [
    if (ev & evFullMac != 0) 'exact address',
    if (ev & evName != 0) wifi ? 'network name' : 'Bluetooth name',
    if (ev & evCompanyId != 0) 'Bluetooth company ID',
    if (ev & evService != 0) 'service UUID',
    if (ev & evPayload != 0) 'advert data',
    if (ev & evMacPrefix != 0) 'vendor MAC prefix',
    if (ev & evBehavior != 0) 'behavior over time',
  ];
  if (parts.isEmpty) return null;
  final only = ev == evMacPrefix ? ' only' : '';
  return 'Matched by ${parts.join(' + ')}$only';
}
