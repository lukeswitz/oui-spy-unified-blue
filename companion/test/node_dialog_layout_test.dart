// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

import 'dart:io';
import 'dart:ui' as ui;

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:oui_spy/core/app_state.dart';
import 'package:oui_spy/core/db/app_database.dart' show AppDatabase, databaseProvider;
import 'package:oui_spy/core/prefs.dart';
import 'package:oui_spy/theme/app_theme.dart';
import 'package:oui_spy/widgets/node_rename_dialog.dart';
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

void main() {
  testWidgets('node dialog at phone width', (tester) async {
    final tmp = Directory.systemTemp.createTempSync('node_dialog');
    addTearDown(() => tmp.deleteSync(recursive: true));
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'), (c) async => null);
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/path_provider'), (c) async => tmp.path);
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final container = ProviderContainer(overrides: [
      sharedPreferencesProvider.overrideWithValue(prefs),
      databaseProvider.overrideWithValue(db),
    ]);
    await _realFonts();
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final app = container.read(appStateProvider);
    app.setNodeLabel('AB12', 'Garage');
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: RepaintBoundary(
        key: const Key('shot'),
        child: MaterialApp(
          theme: AppTheme.darkTheme,
          home: Scaffold(
            body: Consumer(
              builder: (context, ref, _) => TextButton(
                onPressed: () => showNodeRenameDialog(context, app, 'AB12',
                    allowForget: true,
                    ref: ref,
                    control: (Uint8List _) async => true,
                    filters: (Uint8List _) async => true,
                    phoneList: () => const []),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('FORGET'), findsNothing);
    expect(find.text('CLEAR'), findsNothing);
    expect(tester.getCenter(find.text('CANCEL')).dy, tester.getCenter(find.text('SAVE')).dy);
    expect(find.byKey(const Key('node-forget')), findsOneWidget);
    final dir = Platform.environment['DETAIL_SHOT_DIR'];
    if (dir != null) {
      final boundary = tester.renderObject<RenderRepaintBoundary>(find.byKey(const Key('shot')));
      await tester.runAsync(() async {
        final image = await boundary.toImage();
        final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
        File('$dir/node_dialog.png').writeAsBytesSync(bytes!.buffer.asUint8List());
      });
    }
    await tester.tap(find.byKey(const Key('node-label-clear')));
    await tester.pump();
    expect(find.byKey(const Key('node-label-clear')), findsNothing);
    await tester.tap(find.text('SAVE'));
    await tester.pumpAndSettle();
    expect(app.nodeLabels.containsKey('AB12'), isFalse);

    app.setNodeLabel('AB12', 'Garage');
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const Key('node-forget')));
    await tester.tap(find.byKey(const Key('node-forget')));
    await tester.pumpAndSettle();
    expect(find.text('SAVE'), findsNothing);
    expect(app.nodeLabels.containsKey('AB12'), isFalse);
    await tester.pumpWidget(const SizedBox());
  });
}
