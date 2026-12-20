import 'dart:io';

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wallet_aps/main.dart';
import 'package:wallet_aps/ui/skin/app_skin.dart';
import 'package:wallet_aps/widgets/vault_sync_indicator.dart';

const _red = Color(0xffe53935);
final _dot = find.byKey(const Key('vaultSyncIndicator'));

void main() {
  for (final skin in AppSkin.values) {
    testWidgets(
        'password screen shows the source status beside its date ($skin)',
        (tester) async {
      final narrow = defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS;
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = Size(narrow ? 390 : 1280, 900);
      appSkin.value = skin;
      final directory = Directory.systemTemp.createTempSync('sync_indicator_');
      final file = File('${directory.path}/Test wallet.swl')
        ..writeAsStringSync('synthetic');
      addTearDown(() {
        tester.view.resetDevicePixelRatio();
        tester.view.resetPhysicalSize();
        appSkin.value = AppSkin.retro;
        directory.deleteSync(recursive: true);
      });

      var status = <String, Object?>{'modifiedAt': 1000, 'size': 9};
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(spbWalletChannel, (call) async {
        expect(call.method, 'getVaultSourceStatus');
        expect(call.arguments, {'uri': 'content://test/current-wallet'});
        return status;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(spbWalletChannel, null),
      );

      await tester.pumpWidget(WalletApsApp(initialVaultPath: file.path));
      await tester.pumpAndSettle();
      final dynamic shell = tester.state(find.byType(VaultShell));
      shell
          .setState(() => shell.spbWalletUri = 'content://test/current-wallet');
      await tester.pumpAndSettle();

      final prompt = find.byKey(const Key('passwordPrompt'));
      final text = tester.widget<Text>(prompt).textSpan!.toPlainText();
      expect(text, startsWith('Test wallet, '));
      expect(
        find.descendant(
          of: find.byKey(const Key('passwordVaultCaption')),
          matching: _dot,
        ),
        findsOneWidget,
      );
      expect(
          tester.getCenter(_dot).dx, greaterThan(tester.getCenter(prompt).dx));
      expect(
          tester.getRect(_dot).right, lessThan(tester.view.physicalSize.width));
      expect(tester.widget<Icon>(_dot).color, isNot(_red));

      status = {'partial': true};
      await tester.pump(const Duration(seconds: 2));
      await tester.pump();
      expect(tester.widget<Icon>(_dot).color, _red);
      expect(find.byTooltip('База загружается или ещё не загружена полностью'),
          findsOneWidget);

      status = {'modifiedAt': 1000, 'size': 9};
      await tester.pump(const Duration(seconds: 2));
      await tester.pump();
      expect(tester.widget<Icon>(_dot).color, isNot(_red));

      status = {'modifiedAt': 2000, 'size': 10};
      await tester.pump(const Duration(seconds: 2));
      await tester.pump();
      expect(tester.widget<Icon>(_dot).color, _red);
      expect(
          find.byTooltip(
              'Файл базы изменился. Выберите его заново для обновления'),
          findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
        variant: const TargetPlatformVariant({
          TargetPlatform.android,
          TargetPlatform.iOS,
          TargetPlatform.windows,
          TargetPlatform.linux,
        }));
  }

  testWidgets('the indicator is red while an original document is prepared',
      (tester) async {
    await tester.pumpWidget(const MaterialApp(
      home: VaultSyncIndicator(
        path: null,
        uri: null,
        preparing: true,
        channel: spbWalletChannel,
      ),
    ));
    expect(tester.widget<Icon>(_dot).color, _red);
    expect(find.byTooltip('Подготовка файла базы'), findsOneWidget);
  });

  testWidgets('a local file update triggers the indicator', (tester) async {
    final directory = Directory.systemTemp.createTempSync('sync_local_');
    final file = File('${directory.path}/test.swl')..writeAsStringSync('first');
    addTearDown(() => directory.deleteSync(recursive: true));
    await tester.runAsync(() async {
      await tester.pumpWidget(MaterialApp(
        home: VaultSyncIndicator(
          path: file.path,
          uri: null,
          preparing: false,
          channel: spbWalletChannel,
        ),
      ));
      // Use a real timer here because Dart's filesystem I/O is asynchronous.
      await Future<void>.delayed(const Duration(milliseconds: 200));
      file.writeAsStringSync('a newer revision');
      await Future<void>.delayed(const Duration(seconds: 2));
    });
    await tester.pump();
    expect(tester.widget<Icon>(_dot).color, _red);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
