// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

import 'package:flutter/widgets.dart';

mixin ScrollFreeze<T extends StatefulWidget> on State<T> {
  bool _userScrolling = false;
  Widget? _frozenBody;

  bool get userScrolling => _userScrolling;

  Widget frozenWhileScrolling(Widget Function() build) {
    final last = _frozenBody;
    if (_userScrolling && last != null) return last;
    return _frozenBody = build();
  }

  void onScrollSettled() {
    if (mounted) setState(() {});
  }

  Widget scrollFreeze(Widget child) => NotificationListener<ScrollNotification>(
        onNotification: (n) {
          if (n.depth != 0) return false;
          if (n is ScrollStartNotification && n.dragDetails != null) {
            _userScrolling = true;
          } else if (n is ScrollEndNotification && _userScrolling) {
            _userScrolling = false;
            onScrollSettled();
          }
          return false;
        },
        child: child,
      );
}
