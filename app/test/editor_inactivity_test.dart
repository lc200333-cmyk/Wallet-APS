import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show SynchronousFuture;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wallet_aps/main.dart';
import 'package:wallet_aps/spb_wallet/spb_wallet_database.dart';
import 'package:wallet_aps/ui/skin/app_skin.dart';

const _password = 'test-editor-save';
const _templateId = '1111111111111111';
const _cardId = '2222222222222222';
const _folder = 'Existing folder';

enum _Editor {
  folder('categoryNameField'),
  template('templateNameField'),
  card('cardTitleField');

  const _Editor(this.fieldKey);

  final String fieldKey;
}

void main() {
  for (final platform in [TargetPlatform.android, TargetPlatform.windows]) {
    for (final editor in _Editor.values) {
      for (final editing in [false, true]) {
        testWidgets('$platform saves $editor on inactivity (editing: $editing)',
            (tester) async {
          final (state, path) = await _openWallet(tester, platform);
          switch (editor) {
            case _Editor.folder:
              unawaited(state.openCategoryEditorDialog(
                folder:
                    editing ? CategoryTreeNode(_folder, path: _folder) : null,
              ) as Future<void>);
            case _Editor.template:
              unawaited(state.openTemplateDialog(
                template: editing ? state.templateFor(_templateId) : null,
              ) as Future<void>);
            case _Editor.card:
              unawaited(state.openItemDialog(
                item: editing ? state.itemById(_cardId) : null,
              ) as Future<SecretItem?>);
          }
          await tester.pumpAndSettle();
          final field = find.byKey(Key(editor.fieldKey));
          await tester.enterText(field, 'Saved by timer');
          await tester.pumpAndSettle();

          await tester.pump(const Duration(minutes: 2, seconds: 45));
          await tester.pumpAndSettle();
          expect(find.byKey(const Key('inactivityContinueButton')),
              findsOneWidget);
          await tester.pump(const Duration(seconds: 15));
          await tester.pumpAndSettle();

          expect(state.unlocked, isFalse);
          expect(field, findsNothing);
          expect(find.byKey(const Key('passwordInput')), findsOneWidget);
          final reopened = SpbWalletDatabase.open(path, _password);
          try {
            final snapshot = reopened.loadSnapshot();
            final expectedCount = editing ? 1 : 2;
            switch (editor) {
              case _Editor.folder:
                expect(snapshot.categories, hasLength(expectedCount));
                expect(snapshot.categories.map((folder) => folder.name),
                    contains('Saved by timer'));
              case _Editor.template:
                expect(snapshot.templates, hasLength(expectedCount));
                expect(snapshot.templates.map((template) => template.name),
                    contains('Saved by timer'));
              case _Editor.card:
                expect(snapshot.cards, hasLength(expectedCount));
                expect(snapshot.cards.map((card) => card.title),
                    contains('Saved by timer'));
            }
          } finally {
            reopened.close(flush: false);
          }
        }, variant: TargetPlatformVariant.only(platform));
      }
    }
  }

  testWidgets('an invalid draft stays open after the inactivity timeout',
      (tester) async {
    final (state, _) = await _openWallet(tester, TargetPlatform.android);
    unawaited(state.openCategoryEditorDialog(folder: null) as Future<void>);
    await tester.pumpAndSettle();
    final field = find.byKey(const Key('categoryNameField'));
    await tester.enterText(field, 'Draft/name');
    await tester.pumpAndSettle();

    await tester.pump(const Duration(minutes: 2, seconds: 45));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 15));
    await tester.pumpAndSettle();

    expect(state.unlocked, isTrue);
    expect(tester.widget<TextField>(field).controller!.text, 'Draft/name');
    expect(find.byKey(const Key('passwordInput')), findsNothing);
    expect(state.inactivityTimer, isNotNull);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('a read-only vault keeps the draft open after timeout',
      (tester) async {
    final (state, _) = await _openWallet(tester, TargetPlatform.android);
    unawaited(state.openCategoryEditorDialog(folder: null) as Future<void>);
    await tester.pumpAndSettle();
    final field = find.byKey(const Key('categoryNameField'));
    await tester.enterText(field, 'Valid draft');
    state.spbWalletUri = 'content://test/readonly';
    state.spbWalletWritable = false;
    state.lastUserActivityAt =
        DateTime.now().subtract(const Duration(minutes: 8, seconds: 1));
    state.didChangeAppLifecycleState(AppLifecycleState.resumed);
    await tester.pumpAndSettle();

    expect(state.unlocked, isTrue);
    expect(tester.widget<TextField>(field).controller!.text, 'Valid draft');
    expect(state.inactivityTimer, isNotNull);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('an expired exit timer saves an Android document only once',
      (tester) async {
    var writes = 0;
    var exited = false;
    List<String>? savedFolders;
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(spbWalletChannel, (call) {
      if (call.method != 'writeSpbWallet') return SynchronousFuture(null);
      writes++;
      final snapshotPath = (call.arguments as Map)['localPath'] as String;
      final snapshot = SpbWalletDatabase.open(snapshotPath, _password);
      try {
        savedFolders =
            snapshot.loadCategories().map((folder) => folder.name).toList();
      } finally {
        snapshot.close(flush: false);
      }
      return SynchronousFuture(true);
    });
    addTearDown(
        () => messenger.setMockMethodCallHandler(spbWalletChannel, null));
    final (state, path) = await _openWallet(
      tester,
      TargetPlatform.android,
      onExitRequested: () async => exited = true,
    );
    state.spbWalletPath = path;
    state.spbWalletUri = 'content://test/wallet.swl';
    unawaited(state.openCategoryEditorDialog(folder: null) as Future<void>);
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('categoryNameField')),
      'Saved on resume',
    );
    state.lastUserActivityAt =
        DateTime.now().subtract(const Duration(minutes: 8, seconds: 1));
    await tester.runAsync(() => state.closeAfterInactivity() as Future<void>);
    await tester.pumpAndSettle();

    expect(state.unlocked, isFalse, reason: state.message as String?);
    expect(writes, 1);
    expect(savedFolders, contains('Saved on resume'));
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pumpAndSettle();
    expect(exited, isTrue);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));
}

Future<(dynamic, String)> _openWallet(
  WidgetTester tester,
  TargetPlatform platform, {
  Future<void> Function()? onExitRequested,
}) async {
  appSkin.value =
      platform == TargetPlatform.android ? AppSkin.dark : AppSkin.retro;
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize =
      Size(platform == TargetPlatform.android ? 390 : 1280, 900);
  final directory = Directory.systemTemp.createTempSync('editor_inactivity_');
  final path = '${directory.path}${Platform.pathSeparator}wallet.swl';
  addTearDown(() async {
    await tester.pumpWidget(const SizedBox.shrink());
    appSkin.value = AppSkin.retro;
    tester.view.resetDevicePixelRatio();
    tester.view.resetPhysicalSize();
    directory.deleteSync(recursive: true);
  });
  final wallet = SpbWalletDatabase.create(path, _password);
  wallet.createCategory(_folder, '');
  wallet.saveTemplate(const SpbWalletTemplateDraft(
    id: _templateId,
    name: 'Existing template',
    fields: [],
  ));
  wallet.saveCard(const SpbWalletCardDraft(
    id: _cardId,
    title: 'Existing card',
    description: '',
    categoryPath: _folder,
    templateId: _templateId,
    fieldValues: {},
  ));
  await tester.pumpWidget(MaterialApp(
    home: VaultShell(
      initiallyUnlocked: true,
      onExitRequested: onExitRequested,
    ),
  ));
  await tester.pumpAndSettle();
  final dynamic state = tester.state(find.byType(VaultShell));
  state.setState(() {
    state.spbWallet = wallet;
    state.applySpbSnapshot(wallet.loadSnapshot());
  });
  await tester.pumpAndSettle();
  return (state, path);
}
