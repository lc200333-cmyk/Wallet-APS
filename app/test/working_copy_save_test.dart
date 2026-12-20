import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show SynchronousFuture;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wallet_aps/main.dart';
import 'package:wallet_aps/spb_wallet/spb_wallet_database.dart';

const _action = 'Сохранить рабочую копию как…';
const _password = 'working-copy-test';

class _SavePicker extends FilePicker {
  _SavePicker(this.path, this.onOpened);

  final String path;
  final VoidCallback onOpened;
  String? suggestedName;

  @override
  Future<String?> saveFile({
    String? dialogTitle,
    String? fileName,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Uint8List? bytes,
    bool lockParentWindow = false,
  }) {
    expect(dialogTitle, _action);
    suggestedName = fileName;
    onOpened();
    return SynchronousFuture(path);
  }
}

void main() {
  for (final closeFromTimer in [false, true]) {
    testWidgets(
      'a failed ${closeFromTimer ? 'lock' : 'exit'} offers a separate copy',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = Size(closeFromTimer ? 1280 : 390, 850);
        final directory = Directory.systemTemp.createTempSync('working_copy_');
        final originalPath = '${directory.path}/Original.swl';
        final workingPath = '${directory.path}/Working.swl';
        final copyPath = '${directory.path}/Saved.swl';
        SpbWalletDatabase.create(originalPath, _password)
          ..createCategory('Already synced', '')
          ..close();
        final originalBytes = File(originalPath).readAsBytesSync();
        final wallet = SpbWalletDatabase.create(workingPath, _password)
          ..createCategory('Already synced', '')
          ..createCategory('Pending local edits', '');
        addTearDown(() async {
          await tester.pumpWidget(const SizedBox.shrink());
          tester.view.resetDevicePixelRatio();
          tester.view.resetPhysicalSize();
          directory.deleteSync(recursive: true);
        });

        var exitRequested = false;
        var writes = 0;
        final messenger = tester.binding.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(spbWalletChannel, (call) {
          if (call.method != 'writeSpbWallet') return SynchronousFuture(null);
          writes++;
          throw PlatformException(
            code: 'write_failed',
            message: 'Original wallet size changed during backup',
          );
        });
        addTearDown(
          () => messenger.setMockMethodCallHandler(spbWalletChannel, null),
        );
        await tester.pumpWidget(MaterialApp(
          home: VaultShell(
            initiallyUnlocked: true,
            onExitRequested: () async => exitRequested = true,
          ),
        ));
        await tester.pumpAndSettle();
        final dynamic shell = tester.state(find.byType(VaultShell));
        shell.setState(() {
          shell.spbWallet = wallet;
          shell.spbWalletPath = workingPath;
          shell.spbWalletUri = 'content://test/original';
          shell.spbWalletDisplayPath = originalPath;
          shell.markVaultDirty();
        });

        await tester.runAsync(() => (closeFromTimer
            ? shell.closeAfterInactivity()
            : shell.exitApplication()) as Future<void>);
        await tester.pumpAndSettle();
        final button = find.widgetWithText(TextButton, _action);
        expect(button, findsOneWidget);
        expect(tester.getRect(button).right,
            lessThanOrEqualTo(tester.view.physicalSize.width));
        expect(writes, 1);
        expect(exitRequested, isFalse);
        expect(shell.unlocked, isTrue);

        final picker = _SavePicker(copyPath, () {
          // Opening an Android system dialog triggers these transitions.
          shell.didChangeAppLifecycleState(AppLifecycleState.inactive);
          shell.didChangeAppLifecycleState(AppLifecycleState.paused);
          shell.didChangeAppLifecycleState(AppLifecycleState.resumed);
        });
        FilePicker.platform = picker;
        await tester.runAsync(() async {
          await tester.tap(button);
          final deadline = DateTime.now().add(const Duration(seconds: 5));
          while (!File(copyPath).existsSync() &&
              DateTime.now().isBefore(deadline)) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
        });
        await tester.pumpAndSettle();

        expect(picker.suggestedName, 'Original_рабочая_копия.swl');
        expect(writes, 1);
        expect(shell.spbWritePending, isTrue);
        expect(File(originalPath).readAsBytesSync(), originalBytes);
        final saved = SpbWalletDatabase.open(copyPath, _password);
        try {
          expect(
            saved.loadCategories().map((folder) => folder.name),
            contains('Pending local edits'),
          );
        } finally {
          saved.close(flush: false);
        }
      },
      variant: TargetPlatformVariant.only(TargetPlatform.android),
    );
  }
}
