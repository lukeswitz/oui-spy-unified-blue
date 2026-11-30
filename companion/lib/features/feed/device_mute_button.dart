// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:oui_spy/core/notifications/alert_gate.dart';
import 'package:oui_spy/core/notifications/notification_service.dart';
import 'package:oui_spy/widgets/d/d_action_grid.dart';

DAction? deviceMuteAction(BuildContext context, WidgetRef ref, String mac) {
  if (AlertGate.keyOf(mac).length != 17) return null;
  final notif = ref.watch(notificationServiceProvider);
  final muted = notif.isDeviceMuted(mac);
  void toggle() {
    notif.setDeviceMuted(mac, !muted);
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(
      content: Text(muted ? 'Alerts on for this device' : 'Muted. It is still logged, and a watched device still alerts'),
    ));
  }

  return DAction(
    icon: muted ? Icons.notifications_active_outlined : Icons.notifications_off_outlined,
    label: muted ? 'Unmute alerts for this device' : 'Mute alerts for this device',
    onTap: toggle,
  );
}
