// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:oui_spy/core/watchlist_state.dart';
import 'package:oui_spy/features/engines/detection_rules.dart';
import 'package:oui_spy/theme/app_theme.dart';
import 'package:oui_spy/widgets/command_bar.dart';
import 'package:shared_preferences/shared_preferences.dart';

Future<void> _realFonts() async {
  final flutterRoot = Platform.environment['FLUTTER_ROOT'];
  for (final (family, files) in [
    ('Inter', ['assets/fonts/Inter-Regular.ttf', 'assets/fonts/Inter-Medium.ttf', 'assets/fonts/Inter-SemiBold.ttf']),
    ('JetBrainsMono', ['assets/fonts/JetBrainsMono-Regular.ttf', 'assets/fonts/JetBrainsMono-Medium.ttf']),
    ('MaterialIcons', [if (flutterRoot != null) '$flutterRoot/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf']),
  ]) {
    final loader = FontLoader(family);
    for (final f in files) {
      if (File(f).existsSync()) loader.addFont(Future.value(ByteData.sublistView(File(f).readAsBytesSync())));
    }
    await loader.load();
  }
}

Widget _host(Widget child, {double width = 360}) => ProviderScope(
      child: MaterialApp(
        theme: AppTheme.darkTheme,
        home: MediaQuery(
          data: MediaQueryData(size: Size(width, 800)),
          child: Scaffold(body: SizedBox(width: width, child: child)),
        ),
      ),
    );

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('CommandHeader stays one line with many chips at phone width', (tester) async {
    await tester.pumpWidget(_host(CommandHeader(
      title: 'DEVICES',
      count: '12/340',
      chips: [for (var i = 0; i < 8; i++) CommandActiveChip(label: 'FILTER $i', color: AppTheme.accent, onClear: () {})],
    )));
    expect(tester.takeException(), isNull);
    final title = tester.getTopLeft(find.text('DEVICES')).dy;
    final count = tester.getTopLeft(find.text('12/340')).dy;
    expect((title - count).abs(), lessThan(4));
  });

  for (final w in [320.0, 393.0]) {
    testWidgets('HISTORY title is not cut off with five actions at $w wide', (tester) async {
      await tester.pumpWidget(_host(
        CommandHeader(
          title: 'HISTORY',
          count: '17',
          actions: [
            for (final i in [Icons.filter_alt, Icons.arrow_downward, Icons.sensors, Icons.folder_open, Icons.more_vert])
              CommandBarAction(icon: i, label: '$i', onTap: () {}),
          ],
        ),
        width: w,
      ));
      expect(tester.takeException(), isNull);
      final title = find.byKey(const Key('command-header-title'));
      final p = tester.renderObject<RenderParagraph>(find.descendant(of: title, matching: find.byType(RichText)));
      expect(p.didExceedMaxLines, w < 393 ? anything : isFalse);
    });
  }

  for (final w in [393.0, 402.0]) {
    testWidgets('ALERTS title is not cut off with seven actions at $w wide', (tester) async {
      await _realFonts();
      await tester.pumpWidget(_host(
        CommandHeader(
          title: 'ALERTS',
          count: '1234',
          actions: [
            for (final i in [
              Icons.done_all,
              Icons.volume_up_outlined,
              Icons.filter_alt,
              Icons.arrow_downward,
              Icons.sensors,
              Icons.folder_open,
              Icons.more_vert,
            ])
              CommandBarAction(icon: i, label: '$i', onTap: () {}),
          ],
        ),
        width: w,
      ));
      expect(tester.takeException(), isNull);
      final title = find.byKey(const Key('command-header-title'));
      final p = tester.renderObject<RenderParagraph>(find.descendant(of: title, matching: find.byType(RichText)));
      expect(p.didExceedMaxLines, isFalse);
    });
  }

  testWidgets('filter chips take no width from the HISTORY title', (tester) async {
    Future<double> titleWidth(List<Widget> chips) async {
      await tester.pumpWidget(_host(
        CommandHeader(
          title: 'HISTORY',
          count: '3/17',
          chips: chips,
          actions: [
            for (final i in [Icons.filter_alt, Icons.arrow_downward, Icons.sensors, Icons.folder_open, Icons.more_vert])
              CommandBarAction(icon: i, label: '$i', onTap: () {}),
          ],
        ),
        width: 393,
      ));
      expect(tester.takeException(), isNull);
      return tester.getSize(find.byKey(const Key('command-header-title'))).width;
    }

    final bare = await titleWidth(const []);
    final withChips = await titleWidth(
        [for (var i = 0; i < 4; i++) CommandActiveChip(label: 'FILTER $i', color: AppTheme.accent, onClear: () {})]);
    expect(withChips, bare);
  });

  testWidgets('WatchlistPanel shows empty state, then entries; SignaturesPanel renders', (tester) async {
    await tester.pumpWidget(_host(const SingleChildScrollView(
      child: Column(children: [WatchlistPanel(), SignaturesPanel()]),
    )));
    await tester.pumpAndSettle();
    expect(find.text('No rules yet. Add one, add a preset set or import a list.'), findsOneWidget);
    expect(find.text('SIGNATURES'), findsOneWidget);

    final container = ProviderScope.containerOf(tester.element(find.byType(WatchlistPanel)));
    await container.read(watchlistProvider).importText('40:48:6E,Nokia router\nAA:BB:CC:DD:EE:FF,My tag');
    await tester.pumpAndSettle();
    expect(find.text('40:48:6E'), findsOneWidget);
    expect(find.text('Nokia router · Maker prefix (OUI)'), findsOneWidget);
    expect(find.text('2 rules'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.ensureVisible(find.text('40:48:6E'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('40:48:6E'));
    await tester.pumpAndSettle();
    expect(find.text('Edit rule'), findsOneWidget);
    expect(find.text('Enabled'), findsOneWidget);
  });

  testWidgets('WatchlistPanel remove button deletes one rule; Clear list asks, then empties it', (tester) async {
    await tester.pumpWidget(_host(const SingleChildScrollView(child: WatchlistPanel())));
    await tester.pumpAndSettle();
    final container = ProviderScope.containerOf(tester.element(find.byType(WatchlistPanel)));
    final wl = container.read(watchlistProvider);
    await wl.importText('40:48:6E,Nokia router\nAA:BB:CC:DD:EE:FF,My tag\n00:11:22,Bench cam');
    await tester.pumpAndSettle();

    await tester.ensureVisible(find.byTooltip('Remove 40:48:6E'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Remove 40:48:6E'));
    await tester.pumpAndSettle();
    expect(find.text('Edit rule'), findsNothing);
    expect(wl.entries.map((e) => e.identifier.toUpperCase()), ['AA:BB:CC:DD:EE:FF', '00:11:22']);
    expect(find.text('40:48:6E'), findsNothing);

    await tester.tap(find.text('Clear list'));
    await tester.pumpAndSettle();
    expect(find.text('Clear the watchlist?'), findsOneWidget);
    await tester.tap(find.text('CANCEL'));
    await tester.pumpAndSettle();
    expect(wl.entries, hasLength(2));

    await tester.tap(find.text('Clear list'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('CLEAR'));
    await tester.pumpAndSettle();
    expect(wl.entries, isEmpty);
    expect(find.text('No rules yet. Add one, add a preset set or import a list.'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Add Target dismissed by tapping outside closes without errors', (tester) async {
    await tester.pumpWidget(_host(const SingleChildScrollView(child: WatchlistPanel())));
    await tester.tap(find.text('New rule'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).first, '00:11');
    await tester.tapAt(const Offset(5, 5));
    for (var i = 0; i < 30; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    await tester.pumpAndSettle();
    expect(find.text('Add a rule'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Add Target saves an OUI with its description', (tester) async {
    await tester.pumpWidget(_host(const SingleChildScrollView(child: WatchlistPanel())));
    await tester.tap(find.text('New rule'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).at(0), '00:11:22');
    await tester.enterText(find.byType(TextField).at(1), 'Bench cam');
    await tester.tap(find.text('ADD'));
    await tester.pumpAndSettle();
    final container = ProviderScope.containerOf(tester.element(find.byType(WatchlistPanel)));
    final e = container.read(watchlistProvider).entries.single;
    expect(e.identifier.toUpperCase(), '00:11:22');
    expect(e.description, 'Bench cam');
    expect(tester.takeException(), isNull);
  });
}
