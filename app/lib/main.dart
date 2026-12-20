import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:ui' as ui;

import 'package:archive/archive.dart';
import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:file_picker/file_picker.dart';
import 'package:image/image.dart' as image;
import 'package:path_provider/path_provider.dart';
import 'package:pdfrx/pdfrx.dart';

import 'app_version.dart';
import 'data/spb_wallet_repository.dart';
import 'data/legacy_swl/legacy_swl_codec.dart';
import 'controllers/entity_index.dart';
import 'features/cards/field_projection.dart';
import 'features/categories/category_path_index.dart';
import 'features/templates/template_order.dart';
import 'features/templates/template_layout.dart';
import 'features/templates/template_folders.dart';
import 'services/wallet_rekey_service.dart';
import 'services/password_generator.dart';
import 'services/platform/secure_clipboard_service.dart';
import 'ui/skin/app_skin.dart';
import 'widgets/card_surface.dart';
import 'widgets/context_menu_label.dart';
import 'widgets/object_selection_menu_label.dart';
import 'widgets/pointer_draggable.dart';
import 'widgets/workspace_section_bar.dart';
import 'widgets/android_screen_scale.dart';
import 'widgets/backspace_glyph.dart';
import 'widgets/mobile_fixed_text_scale.dart';
import 'widgets/vault_sync_indicator.dart';
import 'widgets/workspace_geometry.dart';

part 'ui/modern/modern_password.dart';
part 'ui/modern/modern_wide.dart';
part 'ui/modern/modern_mobile.dart';
part 'ui/modern/modern_dialogs.dart';

Future<void> main(List<String> arguments) async {
  final initialVaultPath = arguments.cast<String?>().firstWhere(
        (argument) =>
            argument != null &&
            argument.toLowerCase().endsWith('.swl') &&
            File(argument).existsSync(),
        orElse: () => null,
      );
  WidgetsFlutterBinding.ensureInitialized();
  // The PDF attachment preview opens documents through the engine API, which
  // pdfrx requires to be initialised before use.
  pdfrxFlutterInitialize();
  AppSkinStore.directoryProvider = resolveAppStateDirectory;
  appSkin.value = await AppSkinStore.load();
  runApp(WalletApsApp(initialVaultPath: initialVaultPath));
}

/// Program settings directory (recent vaults, interface skin).
Future<Directory> resolveAppStateDirectory() async {
  if (Platform.isAndroid) {
    final directory = Directory('${Directory.systemTemp.parent.path}/files');
    if (!directory.existsSync()) {
      directory.createSync(recursive: true);
    }
    return directory;
  }
  final directory = await getApplicationSupportDirectory();
  if (!directory.existsSync()) {
    directory.createSync(recursive: true);
  }
  return directory;
}

/// Template folders for new bases: saved on this device from an open base,
/// otherwise the layout shipped with the program.
const templateLayoutFileName = 'wallet_aps_template_layout.json';
const bundledTemplateLayoutAsset = 'assets/base_wallet/template_layout.json';

Future<File> templateLayoutFile() async => File(
      '${(await resolveAppStateDirectory()).path}'
      '${Platform.pathSeparator}$templateLayoutFileName',
    );

Future<void> saveTemplateLayoutForNewVaultsFile(TemplateLayout layout) async {
  final file = await templateLayoutFile();
  final temporary = File('${file.path}.part');
  await temporary.writeAsString(
    const JsonEncoder.withIndent('  ').convert(layout.toJson()),
    flush: true,
  );
  await temporary.rename(file.path);
}

Future<TemplateLayout?> loadTemplateLayoutForNewVaults() async {
  try {
    final file = await templateLayoutFile();
    if (await file.exists()) {
      final layout = TemplateLayout.fromJson(
        jsonDecode(await file.readAsString()),
      );
      if (layout != null) return layout;
    }
  } catch (_) {
    // A damaged file falls back to the shipped layout.
  }
  try {
    return TemplateLayout.fromJson(
      jsonDecode(await rootBundle.loadString(bundledTemplateLayoutAsset)),
    );
  } catch (_) {
    return null;
  }
}

final rootScaffoldMessengerKey = GlobalKey<ScaffoldMessengerState>();
final iconPickerWorkspaceKey = GlobalKey();
final appUserActivityPulse = ValueNotifier<int>(0);
const appWindowBackgroundColor = Color(0xffe6e6e6);

void notifyAppUserActivity() {
  appUserActivityPulse.value++;
}

RenderBox? activeRenderBox(BuildContext? context) {
  if (context == null || !context.mounted) return null;
  try {
    final renderObject = context.findRenderObject();
    if (renderObject is RenderBox &&
        renderObject.attached &&
        renderObject.hasSize) {
      return renderObject;
    }
  } on FlutterError {
    // A GlobalKey can briefly retain an inactive element while Flutter moves or
    // removes its subtree. Such an element must not be queried for layout.
  }
  return null;
}

RenderBox? activeRenderBoxForKey(GlobalKey key) =>
    activeRenderBox(key.currentContext);

Rect? activeGlobalRectForKey(GlobalKey key) {
  final renderObject = activeRenderBoxForKey(key);
  if (renderObject == null) return null;
  try {
    final origin = renderObject.localToGlobal(Offset.zero);
    if (!origin.dx.isFinite || !origin.dy.isFinite) return null;
    return Rect.fromPoints(
      origin,
      renderObject.localToGlobal(renderObject.size.bottomRight(Offset.zero)),
    );
  } on FlutterError {
    // Pointer and drag callbacks can arrive while Windows is replacing the
    // keyed subtree. Ignore that event until the next laid-out frame.
    return null;
  }
}

const latestGithubReleaseUri =
    'https://api.github.com/repos/lc200333-cmyk/Wallet-APS/releases/latest';
const githubVersionRequestTimeout = Duration(seconds: 4);
const githubUpdateDownloadTimeout = Duration(minutes: 10);

typedef LatestGithubVersionLoader = Future<String?> Function();
typedef UpdatePackageDownloader = Future<String> Function(
  UpdatePackage package,
);

class UpdatePackage {
  const UpdatePackage({
    required this.version,
    required this.assetName,
    required this.fileName,
    required this.mimeType,
    required this.platformLabel,
  });

  final String version;
  final String assetName;
  final String fileName;
  final String mimeType;
  final String platformLabel;

  Uri get downloadUri => Uri.https(
        'github.com',
        '/lc200333-cmyk/Wallet-APS/releases/download/v$version/$assetName',
      );
}

String? parseGithubReleaseVersion(String responseBody) {
  try {
    final payload = jsonDecode(responseBody);
    if (payload is! Map) return null;
    final tag = payload['tag_name'];
    if (tag is! String) return null;
    final match = RegExp(r'^v?(\d+\.\d+\.\d+)$').firstMatch(tag.trim());
    return match?.group(1);
  } catch (_) {
    return null;
  }
}

Future<String?> fetchLatestGithubVersion() async {
  final client = HttpClient()..connectionTimeout = githubVersionRequestTimeout;
  try {
    return await (() async {
      final request = await client.getUrl(Uri.parse(latestGithubReleaseUri));
      request.headers.set(
        HttpHeaders.acceptHeader,
        'application/vnd.github+json',
      );
      request.headers.set(
        HttpHeaders.userAgentHeader,
        'Wallet-APS/$currentAppVersion',
      );
      final response = await request.close();
      if (response.statusCode != HttpStatus.ok) {
        await response.drain<void>();
        return null;
      }
      final responseBody = await response.transform(utf8.decoder).join();
      return parseGithubReleaseVersion(responseBody);
    })()
        .timeout(githubVersionRequestTimeout);
  } catch (_) {
    return null;
  } finally {
    client.close(force: true);
  }
}

List<int>? _numericVersionParts(String version) {
  final match = RegExp(r'^v?(\d+)\.(\d+)\.(\d+)$').firstMatch(version.trim());
  if (match == null) return null;
  return <int>[
    int.parse(match.group(1)!),
    int.parse(match.group(2)!),
    int.parse(match.group(3)!),
  ];
}

bool isVersionNewer(String candidate, String installed) {
  final candidateParts = _numericVersionParts(candidate);
  final installedParts = _numericVersionParts(installed);
  if (candidateParts == null || installedParts == null) return false;
  for (var index = 0; index < candidateParts.length; index++) {
    if (candidateParts[index] != installedParts[index]) {
      return candidateParts[index] > installedParts[index];
    }
  }
  return false;
}

UpdatePackage? updatePackageForPlatform(
  TargetPlatform platform,
  String version,
) {
  switch (platform) {
    case TargetPlatform.android:
      return UpdatePackage(
        version: version,
        assetName: 'Wallet-APS-android.apk',
        fileName: 'Wallet-APS-android-$version.apk',
        mimeType: 'application/vnd.android.package-archive',
        platformLabel: 'Android',
      );
    case TargetPlatform.windows:
      return UpdatePackage(
        version: version,
        assetName: 'Wallet-APS-Setup.exe',
        fileName: 'Wallet-APS-Setup-$version.exe',
        mimeType: 'application/vnd.microsoft.portable-executable',
        platformLabel: 'Windows',
      );
    case TargetPlatform.linux:
      return UpdatePackage(
        version: version,
        assetName: 'Wallet-APS-linux-amd64.deb',
        fileName: 'Wallet-APS-linux-amd64-$version.deb',
        mimeType: 'application/vnd.debian.binary-package',
        platformLabel: 'Linux',
      );
    case TargetPlatform.fuchsia:
    case TargetPlatform.iOS:
    case TargetPlatform.macOS:
      return null;
  }
}

Future<File> _availableDownloadFile(
  Directory directory,
  String fileName,
) async {
  final dot = fileName.lastIndexOf('.');
  final baseName = dot > 0 ? fileName.substring(0, dot) : fileName;
  final extension = dot > 0 ? fileName.substring(dot) : '';
  for (var suffix = 0; suffix < 1000; suffix++) {
    final candidateName =
        suffix == 0 ? fileName : '$baseName ($suffix)$extension';
    final candidate =
        File('${directory.path}${Platform.pathSeparator}$candidateName');
    if (!await candidate.exists()) return candidate;
  }
  throw const FileSystemException('Не удалось выбрать имя файла обновления');
}

Future<String> _downloadDesktopUpdate(UpdatePackage package) async {
  final directory =
      await getDownloadsDirectory() ?? await getApplicationDocumentsDirectory();
  await directory.create(recursive: true);
  final destination = await _availableDownloadFile(directory, package.fileName);
  final temporary = File(
    '${destination.path}.${DateTime.now().microsecondsSinceEpoch}.part',
  );
  final client = HttpClient()..connectionTimeout = githubVersionRequestTimeout;
  try {
    await (() async {
      final request = await client.getUrl(package.downloadUri);
      request
        ..followRedirects = true
        ..maxRedirects = 8
        ..headers.set(HttpHeaders.acceptHeader, 'application/octet-stream')
        ..headers.set(
          HttpHeaders.userAgentHeader,
          'Wallet-APS/$currentAppVersion',
        );
      final response = await request.close();
      if (response.statusCode != HttpStatus.ok) {
        await response.drain<void>();
        throw HttpException(
          'GitHub вернул код ${response.statusCode}',
          uri: package.downloadUri,
        );
      }
      final output = temporary.openWrite();
      try {
        await output.addStream(response);
        await output.flush();
      } finally {
        await output.close();
      }
      if (!await temporary.exists() || await temporary.length() == 0) {
        throw const FileSystemException('Скачан пустой файл обновления');
      }
      await temporary.rename(destination.path);
    })()
        .timeout(githubUpdateDownloadTimeout);
    return destination.path;
  } finally {
    client.close(force: true);
    if (await temporary.exists()) {
      await temporary.delete();
    }
  }
}

Future<String> downloadUpdatePackage(UpdatePackage package) async {
  if (defaultTargetPlatform == TargetPlatform.android) {
    await spbWalletChannel.invokeMethod<int>(
      'downloadUpdate',
      <String, String>{
        'url': package.downloadUri.toString(),
        'fileName': package.fileName,
        'mimeType': package.mimeType,
      },
    );
    return 'Загрузки/${package.fileName}';
  }
  if (defaultTargetPlatform == TargetPlatform.windows ||
      defaultTargetPlatform == TargetPlatform.linux) {
    return _downloadDesktopUpdate(package);
  }
  throw UnsupportedError('Обновления для этой платформы не поддерживаются');
}

class PasswordVersionLabel extends StatefulWidget {
  const PasswordVersionLabel({
    this.latestVersionLoader,
    this.updateDownloader,
    super.key,
  });

  final LatestGithubVersionLoader? latestVersionLoader;
  final UpdatePackageDownloader? updateDownloader;

  @override
  State<PasswordVersionLabel> createState() => _PasswordVersionLabelState();
}

class _PasswordVersionLabelState extends State<PasswordVersionLabel> {
  String? latestGithubVersion;
  bool downloadStarting = false;

  @override
  void initState() {
    super.initState();
    final runningFlutterTest =
        Platform.environment.containsKey('FLUTTER_TEST') &&
            Platform.environment['FLUTTER_TEST'] != 'false';
    // App Store and TestFlight builds are updated by Apple, not GitHub.
    final appleDistributed = Platform.isIOS || Platform.isMacOS;
    if ((!runningFlutterTest && !appleDistributed) ||
        widget.latestVersionLoader != null) {
      unawaited(loadLatestGithubVersion());
    }
  }

  Future<void> loadLatestGithubVersion() async {
    String? latest;
    try {
      latest = await (widget.latestVersionLoader ?? fetchLatestGithubVersion)();
    } catch (_) {
      return;
    }
    if (!mounted || latest == null || latest.trim().isEmpty) return;
    setState(() => latestGithubVersion = latest!.trim());
  }

  Future<void> offerUpdate() async {
    final latest = latestGithubVersion;
    if (latest == null ||
        downloadStarting ||
        !isVersionNewer(latest, currentAppVersion)) {
      return;
    }
    final package = updatePackageForPlatform(defaultTargetPlatform, latest);
    if (package == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Обновления для этой системы пока недоступны'),
        ),
      );
      return;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Доступно обновление'),
        content: Text(
          'Доступна версия $latest для ${package.platformLabel}. '
          'Скачать установочный файл?',
        ),
        actionsAlignment: MainAxisAlignment.center,
        actions: [
          SizedBox(
            width: 54,
            child: FilledButton(
              key: const Key('cancelUpdateDownload'),
              style: FilledButton.styleFrom(
                backgroundColor: const Color(0xffc62828),
                foregroundColor: Colors.white,
                padding: const EdgeInsets.symmetric(vertical: 10),
              ),
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Icon(Icons.close),
            ),
          ),
          SizedBox(
            width: 54,
            child: FilledButton(
              key: const Key('confirmUpdateDownload'),
              style: FilledButton.styleFrom(
                backgroundColor: const Color(0xff2e7d32),
                foregroundColor: Colors.white,
                padding: const EdgeInsets.symmetric(vertical: 10),
              ),
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Icon(Icons.check),
            ),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    setState(() => downloadStarting = true);
    try {
      final savedTo = await (widget.updateDownloader ?? downloadUpdatePackage)(
        package,
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(content: Text('Скачивание начато: $savedTo')),
        );
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(content: Text('Не удалось скачать обновление: $error')),
        );
    } finally {
      if (mounted) setState(() => downloadStarting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final latest = latestGithubVersion;
    final updateAvailable = latest != null &&
        isVersionNewer(latest, currentAppVersion) &&
        updatePackageForPlatform(defaultTargetPlatform, latest) != null;
    final tokens = WalletSkinTokens.of(context);
    final versionStyle = TextStyle(
      color: tokens.isRetro ? const Color(0xffeeeeee) : tokens.onSurface,
      fontSize: 14,
      fontWeight: FontWeight.normal,
    );
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text('v. $currentAppVersion', style: versionStyle),
        if (latest != null) ...[
          Text(' / ', style: versionStyle),
          Semantics(
            button: updateAvailable,
            label: updateAvailable
                ? 'Скачать обновление Wallet APS $latest'
                : 'Последняя версия Wallet APS $latest',
            child: Tooltip(
              message: updateAvailable
                  ? 'Скачать обновление'
                  : 'Установлена актуальная версия',
              child: InkWell(
                key: const Key('availableGithubVersion'),
                onTap: updateAvailable ? offerUpdate : null,
                borderRadius: BorderRadius.circular(3),
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 2),
                  child: Text(
                    latest,
                    maxLines: 1,
                    softWrap: false,
                    style: versionStyle.copyWith(
                      color: updateAvailable
                          ? const Color(0xffff3b30)
                          : versionStyle.color,
                      fontWeight:
                          updateAvailable ? FontWeight.bold : FontWeight.normal,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ],
    );
  }
}

const spbIconBundleAsset = 'assets/spb_icons.bundle';
const thirdPartyIconBundleAsset = 'assets/third_party/NewIcons.zip';
const brandIconBundleAsset = 'assets/brands/BrendLogo-3D-inner.zip';
List<String> spb64PngIconAssets = [];
Future<List<String>>? spb64PngIconAssetsFuture;
Map<String, Uint8List> spbBundledIconPngs = {};
Map<String, Uint8List> spbEmbeddedIconPngs = {};
List<String> thirdPartyIconAssets = [];
Future<List<String>>? thirdPartyIconAssetsFuture;
Map<String, Uint8List> thirdPartyIconPngs = {};
Map<String, Uint8List> thirdPartyComparablePngs = {};
Directory? userThirdPartyIconDirectoryOverride;
List<String> brandIconAssets = [];
Future<List<String>>? brandIconAssetsFuture;
Map<String, Uint8List> brandIconPngs = {};

class IconCatalogKind {
  const IconCatalogKind(this.storageKey, this.label,
      {this.iconId = 'folder', this.colorId = 'template_gray'});
  final String storageKey;
  final String label;
  final String iconId;
  final String colorId;
  static const spb = IconCatalogKind('spb', 'Базовые');
  static const pictograms = IconCatalogKind('pictograms', 'Значки');
  static const brands = IconCatalogKind('brands', 'Логотипы');
  static const thirdParty = IconCatalogKind('thirdParty', 'Разные');
  static List<IconCatalogKind> get values =>
      [spb, pictograms, brands, thirdParty, ...customIconCatalogs];
  bool get isCustom => storageKey.startsWith('custom-');
  @override
  bool operator ==(Object other) =>
      other is IconCatalogKind && storageKey == other.storageKey;
  @override
  int get hashCode => storageKey.hashCode;
}

List<IconCatalogKind> customIconCatalogs = [];

extension IconCatalogKindUi on IconCatalogKind {
  IconData get icon => switch (this) {
        IconCatalogKind.spb => Icons.account_balance_wallet_outlined,
        IconCatalogKind.pictograms => Icons.category_outlined,
        IconCatalogKind.brands => Icons.storefront_outlined,
        IconCatalogKind.thirdParty => Icons.public_outlined,
        _ => Icons.folder_outlined,
      };
}

Widget iconCatalogFolderImage(IconCatalogKind kind, double size) {
  switch (kind) {
    case IconCatalogKind.spb:
      return templateIconWidget(
        'spb://apk_icons/res/drawable-hdpi/icon_path_wallet.png',
        size: size,
        scaleOriginalToFit: true,
      );
    case IconCatalogKind.pictograms:
    case IconCatalogKind.brands:
    case IconCatalogKind.thirdParty:
      final id = kind == IconCatalogKind.pictograms
          ? 'third-party://NewIcons/Icons0401.png'
          : kind == IconCatalogKind.brands
              ? 'brand://BrendLogo-3D-inner/avg.png'
              : 'third-party://NewIcons/Icons0322.png';
      final bytes = brandIconPngs[id] ?? thirdPartyIconPngs[id];
      if (bytes != null) {
        return Image.memory(bytes,
            width: size,
            height: size,
            fit: BoxFit.contain,
            errorBuilder: (_, __, ___) =>
                Icon(Icons.folder_outlined, size: size));
      }
      return templateIconWidget(id, size: size, scaleOriginalToFit: true);
    default:
      return templateIconWidget(kind.iconId,
          size: size,
          color: templatePictogramColor(kind.colorId),
          scaleOriginalToFit: true);
  }
}

IconCatalogKind? iconCatalogKindFromStorageKey(String value) {
  for (final kind in IconCatalogKind.values) {
    if (kind.storageKey == value) return kind;
  }
  return null;
}

class ManagedIconDragData {
  const ManagedIconDragData(this.iconId);

  final String iconId;
}

Map<String, IconCatalogKind> managedIconLocations = {};
Set<String> hiddenManagedIconIds = {};
Future<void>? managedIconLibraryFuture;
Directory? managedIconCatalogStateDirectoryOverride;
Future<void> _managedIconStateQueue = Future<void>.value();

Future<Directory> managedIconCatalogStateDirectory({
  bool create = false,
}) async {
  final override = managedIconCatalogStateDirectoryOverride;
  final directory = override ??
      Directory(
        '${(await getApplicationSupportDirectory()).path}'
        '${Platform.pathSeparator}Wallet APS'
        '${Platform.pathSeparator}IconCatalog',
      );
  if (create && !await directory.exists()) {
    await directory.create(recursive: true);
  }
  return directory;
}

Future<File> managedIconCatalogStateFile({bool create = false}) async {
  final directory = await managedIconCatalogStateDirectory(create: create);
  return File(
    '${directory.path}${Platform.pathSeparator}catalog.json',
  );
}

IconCatalogKind defaultManagedIconCatalog(String iconId) {
  if (iconId.startsWith('spb://')) return IconCatalogKind.spb;
  if (iconId.startsWith('brand://')) return IconCatalogKind.brands;
  if (iconId.startsWith('third-party://')) {
    return IconCatalogKind.thirdParty;
  }
  return IconCatalogKind.pictograms;
}

IconCatalogKind managedIconCatalogFor(String iconId) =>
    managedIconLocations[iconId] ?? defaultManagedIconCatalog(iconId);

Set<String> allManagedIconIds() => <String>{
      ...spb64PngIconAssets,
      ...templateIcons.map((entry) => entry.id),
      ...brandIconAssets,
      ...thirdPartyIconAssets,
    };

List<String> managedIconIdsFor(IconCatalogKind kind) => allManagedIconIds()
    .where(
      (iconId) =>
          !hiddenManagedIconIds.contains(iconId) &&
          managedIconCatalogFor(iconId) == kind,
    )
    .toList(growable: false);

Future<int> readManagedIconTotal() async {
  Future<Archive> readBundle(String asset) async {
    final data = await rootBundle.load(asset);
    return ZipDecoder().decodeBytes(
      data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
    );
  }

  Iterable<String> pngNames(Archive archive) => archive.files
      .where((file) => file.isFile && file.name.toLowerCase().endsWith('.png'))
      .map((file) => file.name.replaceAll('\\', '/'));

  final bundled = await Future.wait([
    readBundle(spbIconBundleAsset),
    readBundle(brandIconBundleAsset),
    readBundle(thirdPartyIconBundleAsset),
  ]);
  final spbFiles = pngNames(bundled[0]).map((name) => 'spb://$name').toSet();
  final manifest = bundled[0].findFile('icons_64x64.txt');
  final userIcons = await readUserThirdPartyIcons();
  final ids = <String>{
    ...spbPickerManifestIds(
      manifest == null
          ? ''
          : utf8.decode(manifest.content, allowMalformed: true),
      spbFiles.contains,
    ),
    ...templateIcons.map((entry) => entry.id),
    ...pngNames(bundled[1]).map((name) => 'brand://$name'),
    ...pngNames(bundled[2]).map((name) => 'third-party://$name'),
    ...userIcons.keys,
  };
  return queueManagedIconStateOperation(() async {
    try {
      final file = await managedIconCatalogStateFile();
      if (await file.exists()) {
        final state = jsonDecode(await file.readAsString());
        if (state is Map && state['hidden'] is List) {
          ids.removeAll((state['hidden'] as List).map((id) => id.toString()));
        }
      }
    } catch (_) {
      // Optional catalog state does not affect access to the bundled icons.
    }
    return ids.length;
  });
}

Future<void> loadManagedIconLibrary() {
  return managedIconLibraryFuture ??= () async {
    if (spb64PngIconAssets.isEmpty) await loadSpb64PngIconAssets();
    if (brandIconAssets.isEmpty) await loadBrandIconAssets();
    if (thirdPartyIconAssets.isEmpty) await loadThirdPartyIconAssets();
    final locations = <String, IconCatalogKind>{};
    final hidden = <String>{};
    customIconCatalogs = [];
    try {
      final stateFile = await managedIconCatalogStateFile();
      if (await stateFile.exists()) {
        final decoded = jsonDecode(await stateFile.readAsString());
        if (decoded is Map) {
          final folders = decoded['folders'];
          customIconCatalogs = [
            if (folders is List)
              for (final folder in folders)
                if (folder is Map &&
                    folder['id'] is String &&
                    (folder['id'] as String).startsWith('custom-') &&
                    folder['name'] is String)
                  IconCatalogKind(
                      folder['id'] as String, folder['name'] as String,
                      iconId: folder['iconId'] as String? ?? 'folder',
                      colorId: folder['colorId'] as String? ?? 'template_gray'),
          ];
          if (folders is List) {
            for (final folder in folders) {
              if (folder is Map &&
                  folder['iconData'] is String &&
                  folder['iconId'] is String) {
                spbEmbeddedIconPngs[
                        (folder['iconId'] as String).toUpperCase()] =
                    base64Decode(folder['iconData'] as String);
              }
            }
          }
          final rawLocations = decoded['locations'];
          if (rawLocations is Map) {
            for (final entry in rawLocations.entries) {
              final iconId = entry.key.toString();
              final kind = iconCatalogKindFromStorageKey(
                entry.value.toString(),
              );
              if (iconId.isNotEmpty && kind != null) {
                locations[iconId] = kind;
              }
            }
          }
          final rawHidden = decoded['hidden'];
          if (rawHidden is List) {
            hidden.addAll(
              rawHidden.map((entry) => entry.toString()).where(
                    (entry) => entry.isNotEmpty,
                  ),
            );
          }
        }
      }
    } catch (_) {
      // The bundled catalogs remain usable when the optional state is bad.
    }
    managedIconLocations = locations;
    hiddenManagedIconIds = hidden;
  }();
}

Future<T> queueManagedIconStateOperation<T>(Future<T> Function() action) {
  final operation = _managedIconStateQueue.then((_) => action());
  _managedIconStateQueue = operation.then<void>(
    (_) {},
    onError: (Object _, StackTrace __) {},
  );
  return operation;
}

Future<void> saveManagedIconLibraryState() =>
    queueManagedIconStateOperation(_writeManagedIconLibraryState);

Future<void> _writeManagedIconLibraryState() async {
  final stateFile = await managedIconCatalogStateFile(create: true);
  final locations = managedIconLocations.entries.toList()
    ..sort((a, b) => a.key.compareTo(b.key));
  final hidden = hiddenManagedIconIds.toList()..sort();
  final temporary = File(
    '${stateFile.path}.${DateTime.now().microsecondsSinceEpoch}.part',
  );
  try {
    await temporary.writeAsString(
      const JsonEncoder.withIndent('  ').convert({
        'version': 2,
        'folders': [
          for (final folder in customIconCatalogs)
            {
              'id': folder.storageKey,
              'name': folder.label,
              'iconId': folder.iconId,
              'colorId': folder.colorId,
              if (spbEmbeddedIconPngs[folder.iconId.toUpperCase()] != null)
                'iconData': base64Encode(
                    spbEmbeddedIconPngs[folder.iconId.toUpperCase()]!),
            },
        ],
        'locations': {
          for (final entry in locations) entry.key: entry.value.storageKey,
        },
        'hidden': hidden,
      }),
      flush: true,
    );
    if (await stateFile.exists()) await stateFile.delete();
    await temporary.rename(stateFile.path);
  } finally {
    if (await temporary.exists()) await temporary.delete();
  }
}

String spbPickerLogicalIconKey(String iconId) => iconId
    .replaceFirst(RegExp(r'/res/drawable[^/]*/'), '/res/drawable/')
    .toLowerCase();

int spbPickerVariantPriority(String iconId) {
  if (iconId.contains('/drawable-hdpi/')) return 0;
  if (iconId.contains('/drawable-large-hdpi/')) return 1;
  if (iconId.contains('/drawable-large-mdpi/')) return 2;
  return 3;
}

const managedSpbPreviewDrawableDirectory = 'drawable-large-hdpi';

String spbIconIdForDrawableDirectory(String iconId, String directory) {
  if (!iconId.startsWith('spb://')) return iconId;
  return iconId.replaceFirst(
    RegExp(r'/res/drawable[^/]*/'),
    '/res/$directory/',
  );
}

List<String> deduplicateSpbPickerIconIds(Iterable<String> iconIds) {
  final selectedByLogicalIcon = <String, String>{};
  for (final iconId in iconIds) {
    final key = spbPickerLogicalIconKey(iconId);
    final selected = selectedByLogicalIcon[key];
    if (selected == null ||
        spbPickerVariantPriority(iconId) < spbPickerVariantPriority(selected)) {
      selectedByLogicalIcon[key] = iconId;
    }
  }
  return selectedByLogicalIcon.values.toList(growable: false);
}

List<String> spbPickerManifestIds(
  String manifest,
  bool Function(String) containsIcon,
) =>
    deduplicateSpbPickerIconIds(
      manifest
          .split(RegExp(r'\r?\n'))
          .map((path) => normalizeSpbPackedIconId(path.trim()))
          .where((path) =>
              path.toLowerCase().endsWith('.png') && containsIcon(path)),
    );

Future<List<String>> loadSpb64PngIconAssets() {
  return spb64PngIconAssetsFuture ??= () async {
    final data = await rootBundle.load(spbIconBundleAsset);
    final bytes = data.buffer.asUint8List(
      data.offsetInBytes,
      data.lengthInBytes,
    );
    final archive = ZipDecoder().decodeBytes(bytes, verify: true);
    final packedIcons = <String, Uint8List>{};
    String? pickerManifest;
    for (final file in archive.files) {
      if (!file.isFile) continue;
      final normalizedName = file.name.replaceAll('\\', '/');
      if (normalizedName == 'icons_64x64.txt') {
        pickerManifest = utf8.decode(file.content, allowMalformed: true);
      } else if (normalizedName.toLowerCase().endsWith('.png')) {
        packedIcons['spb://$normalizedName'] = Uint8List.fromList(file.content);
      }
    }
    spbBundledIconPngs = packedIcons;
    spb64PngIconAssets =
        spbPickerManifestIds(pickerManifest ?? '', packedIcons.containsKey);
    return spb64PngIconAssets;
  }();
}

const userThirdPartyIconPrefix = 'third-party://User/';
Future<void> _thirdPartyIconRegistrationQueue = Future<void>.value();

class ThirdPartyIconRegistration {
  const ThirdPartyIconRegistration({
    required this.iconId,
    required this.bytes,
    required this.fileName,
    required this.added,
  });

  final String iconId;
  final Uint8List bytes;
  final String fileName;
  final bool added;
}

Future<Directory> userThirdPartyIconDirectory({bool create = false}) async {
  final override = userThirdPartyIconDirectoryOverride;
  final directory = override ??
      Directory(
        '${(await getApplicationSupportDirectory()).path}'
        '${Platform.pathSeparator}Wallet APS'
        '${Platform.pathSeparator}ThirdPartyIcons',
      );
  if (create && !await directory.exists()) {
    await directory.create(recursive: true);
  }
  return directory;
}

bool _sameBytes(Uint8List first, Uint8List second) {
  if (identical(first, second)) return true;
  if (first.length != second.length) return false;
  for (var index = 0; index < first.length; index++) {
    if (first[index] != second[index]) return false;
  }
  return true;
}

Uint8List? comparableThirdPartyIconPng(Uint8List bytes) {
  final decoded = decodeUserIconImage(bytes);
  return decoded == null ? null : normalizeUserIconPng(decoded);
}

String? matchingThirdPartyIconId(Uint8List normalizedPng) {
  return matchingThirdPartyIconIdIn(
    thirdPartyIconPngs,
    thirdPartyComparablePngs,
    normalizedPng,
  );
}

/// Normalizes the bundled icons that a new user icon is compared with. The
/// whole bundle takes tens of seconds, so it runs once, on background
/// isolates, and only when an icon is added.
Future<void> prepareThirdPartyComparablePngs() async {
  final missing = [
    for (final entry in thirdPartyIconPngs.entries)
      if (!thirdPartyComparablePngs.containsKey(entry.key)) entry,
  ];
  if (missing.isEmpty) return;
  final workers = max(1, min(4, Platform.numberOfProcessors - 1));
  final results = await Future.wait([
    for (var worker = 0; worker < workers; worker++)
      _comparablePngsInIsolate([
        for (var index = worker; index < missing.length; index += workers)
          missing[index],
      ]),
  ]);
  for (final result in results) {
    thirdPartyComparablePngs.addAll(result);
  }
}

Future<Map<String, Uint8List>> _comparablePngsInIsolate(
  List<MapEntry<String, Uint8List>> icons,
) =>
    Isolate.run(() => {
          for (final icon in icons)
            icon.key: comparableThirdPartyIconPng(icon.value) ?? icon.value,
        });

String? matchingThirdPartyIconIdIn(
  Map<String, Uint8List> icons,
  Map<String, Uint8List> comparableIcons,
  Uint8List normalizedPng,
) {
  for (final entry in icons.entries) {
    final comparable = comparableIcons[entry.key] ??=
        comparableThirdPartyIconPng(entry.value) ?? entry.value;
    if (_sameBytes(comparable, normalizedPng)) return entry.key;
  }
  return null;
}

String thirdPartyIconFileName(String originalName) {
  final pngName = pngIconFileName(originalName);
  final dot = pngName.lastIndexOf('.');
  final rawBase = dot > 0 ? pngName.substring(0, dot) : pngName;
  final safeBase = rawBase
      .replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1f]'), '_')
      .replaceAll(RegExp(r'[. ]+$'), '')
      .trim();
  return '${safeBase.isEmpty ? 'icon' : safeBase}.png';
}

String fileNameFromPath(String path) {
  final segments = path.split(RegExp(r'[\\/]'));
  return segments.isEmpty ? path : segments.last;
}

String decodeUriComponentOrOriginal(String value) {
  try {
    return Uri.decodeComponent(value);
  } on ArgumentError {
    return value;
  }
}

Future<File> availableThirdPartyIconFile(
  Directory directory,
  String requestedName,
) async {
  final safeName = thirdPartyIconFileName(requestedName);
  final baseName = safeName.substring(0, safeName.length - 4);
  for (var suffix = 0; suffix < 10000; suffix++) {
    final name = suffix == 0 ? safeName : '$baseName ($suffix).png';
    final candidate = File('${directory.path}${Platform.pathSeparator}$name');
    if (!await candidate.exists()) return candidate;
  }
  throw const FileSystemException(
    'Не удалось выбрать имя файла сторонней иконки',
  );
}

Future<ThirdPartyIconRegistration> registerUserThirdPartyIcon(
  Uint8List sourceBytes,
  String sourceName, {
  Directory? storageDirectory,
  bool ensureCatalogLoaded = true,
}) {
  final operation = _thirdPartyIconRegistrationQueue.then(
    (_) => _registerUserThirdPartyIcon(
      sourceBytes,
      sourceName,
      storageDirectory: storageDirectory,
      ensureCatalogLoaded: ensureCatalogLoaded,
    ),
  );
  _thirdPartyIconRegistrationQueue = operation.then<void>(
    (_) {},
    onError: (Object _, StackTrace __) {},
  );
  return operation;
}

Future<ThirdPartyIconRegistration> _registerUserThirdPartyIcon(
  Uint8List sourceBytes,
  String sourceName, {
  Directory? storageDirectory,
  required bool ensureCatalogLoaded,
}) async {
  final decoded = decodeUserIconImage(sourceBytes);
  if (decoded == null) {
    throw const FormatException('Формат изображения не поддерживается.');
  }
  final normalized = normalizeUserIconPng(decoded);
  if (ensureCatalogLoaded) await loadThirdPartyIconAssets();
  await prepareThirdPartyComparablePngs();

  final duplicateId = matchingThirdPartyIconId(normalized);
  if (duplicateId != null) {
    return ThirdPartyIconRegistration(
      iconId: duplicateId,
      bytes: normalized,
      fileName: duplicateId.split('/').last,
      added: false,
    );
  }

  final directory =
      storageDirectory ?? await userThirdPartyIconDirectory(create: true);
  if (!await directory.exists()) await directory.create(recursive: true);
  final destination = await availableThirdPartyIconFile(directory, sourceName);
  final temporary = File(
    '${destination.path}.${DateTime.now().microsecondsSinceEpoch}.part',
  );
  try {
    await temporary.writeAsBytes(normalized, flush: true);
    await temporary.rename(destination.path);
  } finally {
    if (await temporary.exists()) await temporary.delete();
  }

  final storedFileName = fileNameFromPath(destination.path);
  final iconId = '$userThirdPartyIconPrefix$storedFileName';
  thirdPartyIconPngs[iconId] = normalized;
  thirdPartyComparablePngs[iconId] = normalized;
  thirdPartyIconAssets = thirdPartyIconPngs.keys.toList(growable: false)
    ..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
  thirdPartyIconAssetsFuture = Future.value(thirdPartyIconAssets);
  return ThirdPartyIconRegistration(
    iconId: iconId,
    bytes: normalized,
    fileName: storedFileName,
    added: true,
  );
}

void showThirdPartyIconRegistrationMessage(
  BuildContext context,
  ThirdPartyIconRegistration registration,
) {
  ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(
      SnackBar(
        content: Text(
          registration.added
              ? 'Иконка добавлена в каталог «Разные».'
              : 'Такая иконка уже есть в каталоге «Разные».',
        ),
        duration: const Duration(seconds: 2),
      ),
    );
}

Future<ThirdPartyIconRegistration?> registerUserThirdPartyIconWithFeedback(
  BuildContext context,
  Uint8List bytes,
  String fileName,
) async {
  try {
    final registration = await registerUserThirdPartyIcon(bytes, fileName);
    if (context.mounted) {
      showThirdPartyIconRegistrationMessage(context, registration);
    }
    return registration;
  } catch (error) {
    if (context.mounted) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: Text(
              'Не удалось добавить иконку в каталог «Разные»: $error',
            ),
          ),
        );
    }
    return null;
  }
}

Future<Uint8List>? iconsModeImageFuture;

Future<Uint8List> loadIconsModeImage() {
  return iconsModeImageFuture ??= () async {
    final data = await rootBundle.load(thirdPartyIconBundleAsset);
    final archive = ZipDecoder().decodeBytes(
      data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
      verify: true,
    );
    final file = archive.files.firstWhere(
      (file) => file.name.replaceAll('\\', '/') == 'NewIcons/Icons0573.png',
    );
    return Uint8List.fromList(file.content);
  }();
}

Future<List<String>> loadThirdPartyIconAssets() {
  return thirdPartyIconAssetsFuture ??= () async {
    final data = await rootBundle.load(thirdPartyIconBundleAsset);
    final bytes = data.buffer.asUint8List(
      data.offsetInBytes,
      data.lengthInBytes,
    );
    final archive = ZipDecoder().decodeBytes(bytes, verify: true);
    final packedIcons = <String, Uint8List>{};
    for (final file in archive.files) {
      if (!file.isFile) continue;
      final normalizedName = file.name.replaceAll('\\', '/');
      if (!normalizedName.toLowerCase().endsWith('.png')) continue;
      packedIcons['third-party://$normalizedName'] = Uint8List.fromList(
        file.content,
      );
    }
    thirdPartyComparablePngs = await readUserThirdPartyIcons();
    packedIcons.addAll(thirdPartyComparablePngs);
    thirdPartyIconPngs = packedIcons;
    thirdPartyIconAssets = packedIcons.keys.toList(growable: false)
      ..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
    return thirdPartyIconAssets;
  }();
}

Future<Map<String, Uint8List>> readUserThirdPartyIcons() async {
  final icons = <String, Uint8List>{};
  try {
    final directory = await userThirdPartyIconDirectory();
    if (await directory.exists()) {
      final files = await directory
          .list(followLinks: false)
          .where((entry) =>
              entry is File && entry.path.toLowerCase().endsWith('.png'))
          .cast<File>()
          .toList();
      files.sort(
        (a, b) => a.path.toLowerCase().compareTo(b.path.toLowerCase()),
      );
      for (final file in files) {
        try {
          final normalized = comparableThirdPartyIconPng(
            await file.readAsBytes(),
          );
          if (normalized == null) continue;
          // Stored icons were checked against the bundled ones when they
          // were added; normalizing the whole bundle here froze the first
          // opening of "Иконки" for tens of seconds.
          if (matchingThirdPartyIconIdIn(
                icons,
                icons,
                normalized,
              ) !=
              null) {
            continue;
          }
          final name = fileNameFromPath(file.path);
          final iconId = '$userThirdPartyIconPrefix$name';
          icons[iconId] = normalized;
        } catch (_) {
          // An unreadable file must not hide the bundled icon catalog.
        }
      }
    }
  } catch (_) {
    // The bundled catalog remains available if app storage is inaccessible.
  }
  return icons;
}

Future<List<String>> loadBrandIconAssets() {
  return brandIconAssetsFuture ??= () async {
    final data = await rootBundle.load(brandIconBundleAsset);
    final bytes = data.buffer.asUint8List(
      data.offsetInBytes,
      data.lengthInBytes,
    );
    final archive = ZipDecoder().decodeBytes(bytes, verify: true);
    final packedIcons = <String, Uint8List>{};
    for (final file in archive.files) {
      if (!file.isFile) continue;
      final normalizedName = file.name.replaceAll('\\', '/');
      if (!normalizedName.toLowerCase().endsWith('.png')) continue;
      packedIcons['brand://$normalizedName'] = Uint8List.fromList(
        file.content,
      );
    }
    brandIconPngs = packedIcons;
    brandIconAssets = packedIcons.keys.toList(growable: false)
      ..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
    return brandIconAssets;
  }();
}

String normalizeSpbPackedIconId(String iconId) {
  var normalized = iconId.replaceAll('\\', '/');
  const legacyPrefixes = <String>[
    'assets/spb_icons_package/',
    'assets/spb_wallet_libraries/icons/',
  ];
  for (final prefix in legacyPrefixes) {
    if (normalized.startsWith(prefix)) {
      normalized = normalized.substring(prefix.length);
      break;
    }
  }
  return normalized.startsWith('spb://') ? normalized : 'spb://$normalized';
}

Uint8List? spbPackedIconBytes(String iconId) =>
    spbBundledIconPngs[normalizeSpbPackedIconId(iconId)];

Widget spbPackedImage(
  String iconId, {
  double? width,
  double? height,
  BoxFit fit = BoxFit.contain,
  FilterQuality filterQuality = FilterQuality.medium,
  Widget? fallback,
}) {
  final bytes = spbPackedIconBytes(iconId);
  if (bytes == null) return fallback ?? const SizedBox.shrink();
  return Image.memory(
    bytes,
    width: width,
    height: height,
    fit: fit,
    filterQuality: filterQuality,
    gaplessPlayback: true,
    errorBuilder: fallback == null ? null : (_, __, ___) => fallback,
  );
}

Future<void> copySensitiveText(String value) async {
  await SecureClipboardService.copy(value);
}

/// What a card field opens outside the program: a web address in the
/// browser, an e-mail address as a new message in the mail client, a phone
/// number in a messenger, the dialer or another program.
enum CardFieldLink { website, email, phone }

CardFieldLink? cardFieldLinkKind(FieldDefinition field) {
  if (fieldDefinitionIsSecret(field)) return null;
  final label = field.label.toLowerCase();
  if (field.type == 'url' ||
      label.contains('сайт') ||
      label.contains('website') ||
      label == 'url') {
    return CardFieldLink.website;
  }
  if (field.type == 'email' ||
      label.contains('почт') ||
      label.contains('e-mail') ||
      label.contains('email')) {
    return CardFieldLink.email;
  }
  if (field.type == 'phone' ||
      label.contains('телеф') ||
      label.contains('phone') ||
      label.contains('мобильн') ||
      label == 'тел' ||
      label.startsWith('тел.')) {
    return CardFieldLink.phone;
  }
  return null;
}

/// The address to open, or null when [value] is not a usable address. Only
/// http(s), mailto and tel are produced, so a field cannot start a program.
Uri? cardFieldLinkUri(CardFieldLink kind, String value) {
  final text = value.trim();
  if (text.isEmpty) return null;
  switch (kind) {
    case CardFieldLink.website:
      if (text.contains(RegExp(r'\s'))) return null;
      final withScheme =
          RegExp(r'^[a-z][a-z0-9+.-]*://', caseSensitive: false).hasMatch(text)
              ? text
              : 'https://$text';
      final uri = Uri.tryParse(withScheme);
      if (uri == null ||
          !(uri.scheme == 'http' || uri.scheme == 'https') ||
          uri.host.isEmpty) {
        return null;
      }
      return uri;
    case CardFieldLink.email:
      if (text.contains(RegExp(r'\s'))) return null;
      final address =
          text.toLowerCase().startsWith('mailto:') ? text.substring(7) : text;
      if (!RegExp(r'^[^@<>"]+@[^@<>"]+\.[^@<>"]+$').hasMatch(address)) {
        return null;
      }
      return Uri(scheme: 'mailto', path: address);
    case CardFieldLink.phone:
      final number = phoneNumberForLinks(text);
      return number == null ? null : Uri(scheme: 'tel', path: number);
  }
}

/// "+7 (999) 123-45-67" → "+79991234567". Spaces, dashes, dots and brackets
/// are dropped; anything else, or fewer than 5 or more than 15 digits, is not
/// a phone number.
String? phoneNumberForLinks(String value) {
  final text = value.trim();
  if (!RegExp(r'^\+?[\d\s().-]+$').hasMatch(text)) return null;
  final digits = text.replaceAll(RegExp(r'\D'), '');
  if (digits.length < 5 || digits.length > 15) return null;
  return text.startsWith('+') ? '+$digits' : digits;
}

({CardFieldLink kind, Uri uri})? cardFieldLinkFor(
  FieldDefinition field,
  String? value,
) {
  final kind = cardFieldLinkKind(field);
  if (kind == null || value == null) return null;
  final uri = cardFieldLinkUri(kind, value);
  return uri == null ? null : (kind: kind, uri: uri);
}

/// Programs offered for a phone number.
enum PhoneLinkAction { whatsApp, telegram, call, sms, other }

/// The address each phone choice opens; [PhoneLinkAction.other] lets the
/// system list every program that handles phone numbers.
Uri phoneLinkActionUri(PhoneLinkAction action, String number) {
  final digits = number.replaceAll('+', '');
  return switch (action) {
    PhoneLinkAction.whatsApp => Uri.parse('https://wa.me/$digits'),
    PhoneLinkAction.telegram => Uri.parse('https://t.me/+$digits'),
    PhoneLinkAction.call ||
    PhoneLinkAction.other =>
      Uri(scheme: 'tel', path: number),
    PhoneLinkAction.sms => Uri(scheme: 'sms', path: number),
  };
}

Future<PhoneLinkAction?> showPhoneLinkDialog(
  BuildContext context,
  String number,
) {
  return showDialog<PhoneLinkAction>(
    context: context,
    builder: (context) {
      Widget option(PhoneLinkAction action, IconData icon, String label) =>
          SimpleDialogOption(
            key: ValueKey('phoneLinkAction-${action.name}'),
            onPressed: () => Navigator.pop(context, action),
            child: Row(
              children: [
                Icon(icon, size: 22),
                const SizedBox(width: 14),
                Expanded(child: Text(label)),
              ],
            ),
          );
      return SimpleDialog(
        key: const Key('phoneLinkDialog'),
        title: Text(number),
        children: [
          option(PhoneLinkAction.whatsApp, Icons.chat_outlined, 'WhatsApp'),
          option(PhoneLinkAction.telegram, Icons.send_outlined, 'Telegram'),
          option(PhoneLinkAction.call, Icons.call_outlined, 'Набор номера'),
          option(PhoneLinkAction.sms, Icons.sms_outlined, 'SMS'),
          option(
            PhoneLinkAction.other,
            Icons.apps_outlined,
            'Другая программа…',
          ),
        ],
      );
    },
  );
}

/// Globe, envelope or phone next to the copy button of a card field: opens
/// the address in the default browser, a new message in the mail client, or
/// offers the programs for a phone number.
Widget cardFieldLinkButton(
  BuildContext context,
  FieldDefinition field,
  ({CardFieldLink kind, Uri uri}) link,
) {
  final tokens = WalletSkinTokens.of(context);
  final (icon, tooltip, failure) = switch (link.kind) {
    CardFieldLink.website => (
        Icons.public,
        'Открыть сайт в браузере',
        'Не удалось открыть браузер.',
      ),
    CardFieldLink.email => (
        Icons.mail_outline,
        'Написать письмо',
        'Не удалось открыть почтовую программу.',
      ),
    CardFieldLink.phone => (
        Icons.phone_outlined,
        'Позвонить или написать',
        'Не удалось открыть программу для этого номера.',
      ),
  };
  return SizedBox(
    width: 36,
    child: IconButton(
      key: ValueKey('cardPreviewOpenLink-${field.id}'),
      padding: EdgeInsets.zero,
      tooltip: tooltip,
      icon: Icon(
        icon,
        size: 17,
        color:
            tokens.isRetro ? const Color(0xff777777) : tokens.onSurfaceVariant,
      ),
      onPressed: () async {
        var uri = link.uri;
        var chooser = false;
        if (link.kind == CardFieldLink.phone) {
          final action = await showPhoneLinkDialog(context, uri.path);
          if (action == null) return;
          uri = phoneLinkActionUri(action, uri.path);
          chooser = action == PhoneLinkAction.other;
        }
        try {
          await cardFieldLinkOpener(uri, chooser: chooser);
        } catch (_) {
          rootScaffoldMessengerKey.currentState
            ?..hideCurrentSnackBar()
            ..showSnackBar(SnackBar(content: Text(failure)));
        }
      },
    ),
  );
}

/// Replaced in tests.
Future<void> Function(Uri uri, {bool chooser}) cardFieldLinkOpener =
    openExternalUri;

/// Opens [uri] with the system's default program for it. With [chooser],
/// Android lists every program that handles it; elsewhere the system's own
/// association decides.
Future<void> openExternalUri(Uri uri, {bool chooser = false}) async {
  if (Platform.isAndroid || Platform.isIOS || Platform.isMacOS) {
    await spbWalletChannel.invokeMethod<void>(
      'openExternalUri',
      {'uri': uri.toString(), 'chooser': chooser},
    );
  } else if (Platform.isWindows) {
    await Process.start(
      'rundll32.exe',
      ['url.dll,FileProtocolHandler', uri.toString()],
      mode: ProcessStartMode.detached,
    );
  } else {
    await Process.start(
      Platform.isMacOS ? 'open' : 'xdg-open',
      [uri.toString()],
      mode: ProcessStartMode.detached,
    );
  }
}

Future<void> copyCardFieldValue(String value) async {
  await copySensitiveText(value);
  rootScaffoldMessengerKey.currentState
    ?..hideCurrentSnackBar()
    ..showSnackBar(
      const SnackBar(
        content: Text('Скопировано'),
        duration: Duration(milliseconds: 900),
        behavior: SnackBarBehavior.floating,
      ),
    );
}

Widget desktopCardTextContextMenu(
  BuildContext context,
  EditableTextState editableTextState,
) {
  final value = editableTextState.textEditingValue;
  final selection = value.selection;
  final selectedText = selection.isValid && !selection.isCollapsed
      ? selection.textInside(value.text)
      : '';
  final defaultItems = {
    for (final item in editableTextState.contextMenuButtonItems)
      item.type: item,
  };
  final items = <ContextMenuButtonItem>[
    ContextMenuButtonItem(
      type: ContextMenuButtonType.cut,
      label: 'Cut',
      onPressed: defaultItems[ContextMenuButtonType.cut]?.onPressed,
    ),
    ContextMenuButtonItem(
      type: ContextMenuButtonType.copy,
      label: 'Copy',
      onPressed: selectedText.isEmpty
          ? defaultItems[ContextMenuButtonType.copy]?.onPressed
          : () async {
              editableTextState.hideToolbar();
              await copyCardFieldValue(selectedText);
            },
    ),
    ContextMenuButtonItem(
      type: ContextMenuButtonType.paste,
      label: 'Paste',
      onPressed: defaultItems[ContextMenuButtonType.paste]?.onPressed,
    ),
    ContextMenuButtonItem(
      type: ContextMenuButtonType.share,
      label: 'Share',
      onPressed: selectedText.isEmpty
          ? null
          : () async {
              editableTextState.hideToolbar();
              await copyCardFieldValue(selectedText);
            },
    ),
  ];
  return AdaptiveTextSelectionToolbar.buttonItems(
    anchors: editableTextState.contextMenuAnchors,
    buttonItems: items,
  );
}

bool get usesTouchTextSelection =>
    defaultTargetPlatform == TargetPlatform.android ||
    defaultTargetPlatform == TargetPlatform.iOS;

class WalletApsApp extends StatelessWidget {
  const WalletApsApp({
    this.initialVaultPath,
    this.onExitRequested,
    super.key,
  });

  final String? initialVaultPath;
  final Future<void> Function()? onExitRequested;

  @override
  Widget build(BuildContext context) {
    final baseTheme = ThemeData(
      useMaterial3: true,
      fontFamily: platformFontFamily,
      colorScheme: ColorScheme.fromSeed(
        seedColor: const Color(0xff2d6f73),
        brightness: Brightness.light,
      ),
      scaffoldBackgroundColor: appWindowBackgroundColor,
      dialogTheme: const DialogThemeData(
        backgroundColor: appWindowBackgroundColor,
        surfaceTintColor: Colors.transparent,
      ),
      visualDensity: VisualDensity.standard,
      scrollbarTheme: const ScrollbarThemeData(
        thickness: WidgetStatePropertyAll<double>(13.6),
      ),
    );
    TextStyle enlarged(TextStyle? style, double defaultSize) =>
        (style ?? const TextStyle()).copyWith(
          fontSize: (style?.fontSize ?? defaultSize) + 2,
          fontWeight: FontWeight.normal,
        );
    final baseText = baseTheme.textTheme;
    final enlargedText = TextTheme(
      displayLarge: enlarged(baseText.displayLarge, 57),
      displayMedium: enlarged(baseText.displayMedium, 45),
      displaySmall: enlarged(baseText.displaySmall, 36),
      headlineLarge: enlarged(baseText.headlineLarge, 32),
      headlineMedium: enlarged(baseText.headlineMedium, 28),
      headlineSmall: enlarged(baseText.headlineSmall, 24),
      titleLarge: enlarged(baseText.titleLarge, 22),
      titleMedium: enlarged(baseText.titleMedium, 16),
      titleSmall: enlarged(baseText.titleSmall, 14),
      bodyLarge: enlarged(baseText.bodyLarge, 16),
      bodyMedium: enlarged(baseText.bodyMedium, 14),
      bodySmall: enlarged(baseText.bodySmall, 12),
      labelLarge: enlarged(baseText.labelLarge, 14),
      labelMedium: enlarged(baseText.labelMedium, 12),
      labelSmall: enlarged(baseText.labelSmall, 11),
    );
    final popupMenuTextStyle =
        (enlargedText.labelLarge ?? const TextStyle()).copyWith(
      fontSize: (enlargedText.labelLarge?.fontSize ?? 16) + 1,
    );
    final retroTheme = baseTheme.copyWith(
      textTheme: enlargedText.apply(fontFamily: platformFontFamily),
      popupMenuTheme: PopupMenuThemeData(textStyle: popupMenuTextStyle),
      extensions: const [WalletSkinTokens.retro],
    );
    return ValueListenableBuilder<AppSkin>(
      valueListenable: appSkin,
      builder: (context, skin, _) {
        final modern = skin != AppSkin.retro;
        return MaterialApp(
          scaffoldMessengerKey: rootScaffoldMessengerKey,
          title: 'Wallet APS',
          debugShowCheckedModeBanner: false,
          themeAnimationDuration: Duration.zero,
          builder: (context, child) {
            final content = AppUserActivityRegion(
              child: AndroidScreenScale(
                child: MobileFixedTextScale(
                  child: child ?? const SizedBox.shrink(),
                ),
              ),
            );
            if (!modern) return content;
            return AnnotatedRegion<SystemUiOverlayStyle>(
              value: (skin == AppSkin.dark
                      ? SystemUiOverlayStyle.light
                      : SystemUiOverlayStyle.dark)
                  .copyWith(
                statusBarColor: Colors.transparent,
                systemNavigationBarColor: Colors.transparent,
                systemNavigationBarDividerColor: Colors.transparent,
              ),
              child: content,
            );
          },
          theme: switch (skin) {
            AppSkin.retro => retroTheme,
            AppSkin.light => buildModernTheme(Brightness.light),
            AppSkin.dark => buildModernTheme(Brightness.dark),
          },
          home: VaultShell(
            initialVaultPath: initialVaultPath,
            onExitRequested: onExitRequested,
          ),
        );
      },
    );
  }
}

class AppUserActivityRegion extends StatelessWidget {
  const AppUserActivityRegion({required this.child, super.key});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (_) => notifyAppUserActivity(),
      onPointerMove: (_) => notifyAppUserActivity(),
      onPointerHover: (_) => notifyAppUserActivity(),
      onPointerSignal: (_) => notifyAppUserActivity(),
      child: Focus(
        canRequestFocus: false,
        onKeyEvent: (_, __) {
          notifyAppUserActivity();
          return KeyEventResult.ignored;
        },
        child: child,
      ),
    );
  }
}

class PaletteColor {
  const PaletteColor(this.id, this.label, this.bg, this.fg);

  final String id;
  final String label;
  final Color bg;
  final Color fg;
}

class EnsureVisibleWhenFocused extends StatelessWidget {
  const EnsureVisibleWhenFocused({required this.child, super.key});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Focus(
      onFocusChange: (focused) {
        if (!focused) return;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!context.mounted) return;
          Scrollable.ensureVisible(
            context,
            duration: const Duration(milliseconds: 180),
            curve: Curves.easeOut,
            alignment: 0.3,
          );
        });
      },
      child: child,
    );
  }
}

class TemplateIcon {
  const TemplateIcon(this.id, this.label, this.symbol);

  final String id;
  final String label;
  final String symbol;
}

class FieldDefinition {
  const FieldDefinition({
    required this.id,
    required this.label,
    required this.type,
    this.required = false,
    this.secret = false,
  });

  final String id;
  final String label;
  final String type;
  final bool required;
  final bool secret;

  Map<String, dynamic> toJson() => {
        'id': id,
        'label': label,
        'type': type,
        'required': required,
        'secret': secret,
      };

  factory FieldDefinition.fromJson(Map<String, dynamic> json) =>
      FieldDefinition(
        id: json['id'] as String,
        label: json['label'] as String,
        type: json['type'] as String,
        required: json['required'] == true,
        secret: json['secret'] == true,
      );
}

class CardTemplate {
  const CardTemplate({
    required this.id,
    required this.name,
    required this.iconId,
    required this.colorId,
    required this.fields,
    this.builtIn = false,
    this.embeddedIconBase64,
    this.iconFileName,
    this.spbColor,
    this.categoryPath = '',
  });

  final String id;
  final String name;
  final String iconId;
  final String colorId;
  final List<FieldDefinition> fields;
  final bool builtIn;
  final String? embeddedIconBase64;
  final String? iconFileName;
  final int? spbColor;
  final String categoryPath;

  String get displayName =>
      templateLabelInFolder(name, templateFolderFor(name, categoryPath));

  String get displayCategoryPath => templateCategoryPathFor(name, categoryPath);

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'iconId': iconId,
        'colorId': colorId,
        'builtIn': builtIn,
        'embeddedIconBase64': embeddedIconBase64,
        'iconFileName': iconFileName,
        'spbColor': spbColor,
        'categoryPath': categoryPath,
        'fields': fields.map((field) => field.toJson()).toList(),
      };

  factory CardTemplate.fromJson(Map<String, dynamic> json) => CardTemplate(
        id: json['id'] as String,
        name: json['name'] as String,
        iconId: json['iconId'] as String,
        colorId: json['colorId'] as String,
        builtIn: json['builtIn'] == true,
        embeddedIconBase64: json['embeddedIconBase64'] as String?,
        iconFileName: json['iconFileName'] as String?,
        spbColor: json['spbColor'] as int?,
        categoryPath: json['categoryPath'] as String? ?? '',
        fields: (json['fields'] as List<dynamic>)
            .map((field) =>
                FieldDefinition.fromJson(field as Map<String, dynamic>))
            .toList(),
      );
}

class SecretItem {
  const SecretItem({
    required this.id,
    required this.templateId,
    required this.title,
    required this.category,
    required this.colorId,
    required this.values,
    required this.modifiedAt,
    this.attachments = const [],
    this.hitCount = 0,
    this.iconId,
    this.backgroundImageBase64,
    this.spbColor,
    this.fieldOrder = const [],
    this.hiddenFieldIds = const {},
    this.customFields = const [],
  });

  final String id;
  final String templateId;
  final String title;
  final String category;
  final String colorId;
  final Map<String, String> values;
  final DateTime modifiedAt;
  final List<SecretAttachment> attachments;
  final int hitCount;
  final String? iconId;
  final String? backgroundImageBase64;
  // Точный RGB-цвет карточки, как он хранится в .swl (spbwlt_CardView.CardColor).
  // Если задан, имеет приоритет над colorId при отрисовке и сохранении, чтобы
  // не "квантовать" оригинальный цвет SPB Wallet до одного из 7 пресетов палитры.
  final int? spbColor;
  final List<String> fieldOrder;
  final Set<String> hiddenFieldIds;
  final List<FieldDefinition> customFields;

  Map<String, dynamic> toJson() => {
        'id': id,
        'templateId': templateId,
        'title': title,
        'category': category,
        'colorId': colorId,
        'values': values,
        'modifiedAt': modifiedAt.toIso8601String(),
        'attachments':
            attachments.map((attachment) => attachment.toJson()).toList(),
        'hitCount': hitCount,
        'iconId': iconId,
        'backgroundImageBase64': backgroundImageBase64,
        'spbColor': spbColor,
        'fieldOrder': fieldOrder,
        'hiddenFieldIds': hiddenFieldIds.toList(),
        'customFields': customFields.map((field) => field.toJson()).toList(),
      };

  factory SecretItem.fromJson(Map<String, dynamic> json) => SecretItem(
        id: json['id'] as String,
        templateId: json['templateId'] as String,
        title: json['title'] as String,
        category: json['category'] as String? ?? '',
        colorId: json['colorId'] as String? ?? 'neutral',
        values:
            Map<String, String>.from(json['values'] as Map<dynamic, dynamic>),
        modifiedAt: DateTime.parse(json['modifiedAt'] as String),
        attachments: (json['attachments'] as List<dynamic>? ?? [])
            .map(
              (attachment) =>
                  SecretAttachment.fromJson(attachment as Map<String, dynamic>),
            )
            .toList(),
        hitCount: json['hitCount'] as int? ?? 0,
        iconId: json['iconId'] as String?,
        backgroundImageBase64: json['backgroundImageBase64'] as String?,
        spbColor: json['spbColor'] as int?,
        fieldOrder: List<String>.from(json['fieldOrder'] as List? ?? const []),
        hiddenFieldIds: Set<String>.from(
          json['hiddenFieldIds'] as List? ?? const [],
        ),
        customFields: (json['customFields'] as List? ?? const [])
            .map((field) => FieldDefinition.fromJson(
                Map<String, dynamic>.from(field as Map)))
            .toList(),
      );
}

int _swtUint32(Uint8List bytes, int offset) {
  if (offset < 0 || offset + 4 > bytes.length) {
    throw const FormatException('Повреждённый файл шаблона.');
  }
  return ByteData.sublistView(
    bytes,
    offset,
    offset + 4,
  ).getUint32(0, Endian.little);
}

String _swtUtf16(Uint8List bytes, int offset, int length) {
  if (length < 0 || offset < 0 || offset + length * 2 > bytes.length) {
    throw const FormatException('Повреждённая строка шаблона.');
  }
  final data = ByteData.sublistView(bytes, offset, offset + length * 2);
  return String.fromCharCodes([
    for (var index = 0; index < length; index++)
      data.getUint16(index * 2, Endian.little),
  ]);
}

bool _swtBytesEqual(Uint8List bytes, int offset, Uint8List expected) {
  if (offset < 0 || offset + expected.length > bytes.length) return false;
  for (var index = 0; index < expected.length; index++) {
    if (bytes[offset + index] != expected[index]) return false;
  }
  return true;
}

CardTemplate decodeSwtTemplate(Uint8List bytes) {
  try {
    final decoded = jsonDecode(utf8.decode(bytes));
    final envelope = Map<String, dynamic>.from(decoded as Map);
    final value = envelope['template'] ?? envelope;
    final template = CardTemplate.fromJson(
      Map<String, dynamic>.from(value as Map),
    );
    return CardTemplate(
      id: template.id,
      name: template.name,
      iconId: template.iconId,
      colorId: template.colorId,
      fields: template.fields,
      embeddedIconBase64: template.embeddedIconBase64,
      iconFileName: template.iconFileName,
      spbColor: template.spbColor,
    );
  } catch (_) {
    return decodeLegacySpbSwtTemplate(bytes);
  }
}

CardTemplate decodeLegacySpbSwtTemplate(Uint8List bytes) {
  const signature = 'serialization::archive';
  if (bytes.length < 80 ||
      _swtUint32(bytes, 0) != signature.length ||
      ascii.decode(bytes.sublist(4, 4 + signature.length)) != signature) {
    throw const FormatException('Неподдерживаемый формат SWT.');
  }

  Uint8List? templateId;
  String? templateName;
  var fieldsStart = 0;
  for (var offset = 30; offset + 20 < min(bytes.length, 180); offset++) {
    if (_swtUint32(bytes, offset) != 8) continue;
    final nameLength = _swtUint32(bytes, offset + 12);
    if (nameLength < 1 || nameLength > 200) continue;
    final nameEnd = offset + 16 + nameLength * 2;
    if (nameEnd > bytes.length) continue;
    final candidate = _swtUtf16(bytes, offset + 16, nameLength).trim();
    if (candidate.isEmpty || candidate.contains('\u0000')) continue;
    templateId = Uint8List.fromList(bytes.sublist(offset + 4, offset + 12));
    templateName = candidate;
    fieldsStart = nameEnd;
    break;
  }
  if (templateId == null || templateName == null) {
    throw const FormatException('В SWT не найден шаблон.');
  }

  final fieldsByPriority = <int, FieldDefinition>{};
  for (var offset = fieldsStart; offset + 36 <= bytes.length; offset++) {
    if (_swtUint32(bytes, offset) != 8) continue;
    final nameLength = _swtUint32(bytes, offset + 12);
    if (nameLength < 1 || nameLength > 200) continue;
    final nameOffset = offset + 16;
    final templateLengthOffset = nameOffset + nameLength * 2;
    if (templateLengthOffset + 24 > bytes.length ||
        _swtUint32(bytes, templateLengthOffset) != 8 ||
        !_swtBytesEqual(bytes, templateLengthOffset + 4, templateId)) {
      continue;
    }
    final fieldTypeId = _swtUint32(bytes, templateLengthOffset + 12);
    final priority = _swtUint32(bytes, templateLengthOffset + 16);
    if (fieldTypeId < 1 || fieldTypeId > 8 || priority > 500) continue;
    final name = _swtUtf16(bytes, nameOffset, nameLength).trim();
    if (name.isEmpty || name.contains('\u0000')) continue;
    final fieldId = bytes
        .sublist(offset + 4, offset + 12)
        .map((value) => value.toRadixString(16).padLeft(2, '0'))
        .join()
        .toUpperCase();
    final type = spbFieldTypeToUi(fieldTypeId, name);
    fieldsByPriority.putIfAbsent(
      priority,
      () => FieldDefinition(
        id: fieldId,
        label: name,
        type: type,
        secret: fieldTypeIsSecret(type),
      ),
    );
  }
  final priorities = fieldsByPriority.keys.toList()..sort();
  final fields = [
    for (final priority in priorities) fieldsByPriority[priority]!,
  ];
  if (fields.isEmpty) {
    throw const FormatException('В SWT не найдены поля шаблона.');
  }
  return CardTemplate(
    id: makeId('tpl'),
    name: templateName,
    iconId: defaultIconForTemplateName(
      templateName,
      fields.map((field) => field.label),
    ),
    colorId: 'neutral',
    fields: fields,
  );
}

class SecretAttachment {
  const SecretAttachment({
    required this.id,
    required this.fileName,
    required this.size,
    this.decodeError,
    this.pendingBytes,
    this.deleted = false,
  });

  final String id;
  final String fileName;
  final int size;
  final String? decodeError;
  final List<int>? pendingBytes;
  final bool deleted;

  SecretAttachment copyWith({
    String? id,
    String? fileName,
    int? size,
    String? decodeError,
    List<int>? pendingBytes,
    bool? deleted,
  }) =>
      SecretAttachment(
        id: id ?? this.id,
        fileName: fileName ?? this.fileName,
        size: size ?? this.size,
        decodeError: decodeError,
        pendingBytes: pendingBytes ?? this.pendingBytes,
        deleted: deleted ?? this.deleted,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'fileName': fileName,
        'size': size,
        'decodeError': decodeError,
      };

  factory SecretAttachment.fromJson(Map<String, dynamic> json) =>
      SecretAttachment(
        id: json['id'] as String,
        fileName: json['fileName'] as String,
        size: json['size'] as int? ?? -1,
        decodeError: json['decodeError'] as String?,
      );
}

class CategoryTreeNode {
  CategoryTreeNode(
    this.name, {
    this.path = '',
    this.iconId,
    this.colorId,
    this.id,
  });

  final String name;
  final String path;
  final String? iconId;
  final String? colorId;
  final String? id;
  final Map<String, CategoryTreeNode> children = {};
  final List<SecretItem> cards = [];

  bool get isEmpty => children.isEmpty && cards.isEmpty;

  int get subtreeCardCount => children.values.fold(
        cards.length,
        (total, child) => total + child.subtreeCardCount,
      );
}

enum SessionTrashKind { card, folder, template }

class SessionTrashEntry {
  const SessionTrashEntry({
    required this.kind,
    required this.id,
    required this.title,
    required this.iconId,
  });

  final SessionTrashKind kind;
  final String id;
  final String title;
  final String iconId;
}

class SessionUndoEntry {
  const SessionUndoEntry({
    required this.label,
    required this.iconId,
    required this.databaseSnapshot,
    required this.trash,
    required this.trashCardIds,
    required this.trashFolderPaths,
    required this.trashTemplateIds,
  });

  final String label;
  final String iconId;
  final SpbWalletUndoSnapshot databaseSnapshot;
  final List<SessionTrashEntry> trash;
  final Set<String> trashCardIds;
  final Set<String> trashFolderPaths;
  final Set<String> trashTemplateIds;
}

class ExistingVault {
  const ExistingVault({
    required this.title,
    this.path,
    this.uri,
    this.displayPath,
  });

  final String title;
  final String? path;
  final String? uri;
  final String? displayPath;

  String get key => uri ?? path ?? title;

  Map<String, dynamic> toJson() => {
        'title': title,
        if (path != null) 'path': path,
        if (uri != null) 'uri': uri,
        if (displayPath != null) 'displayPath': displayPath,
      };

  factory ExistingVault.fromJson(Map<String, dynamic> json) {
    final title = json['title']?.toString();
    final path = json['path']?.toString();
    final uri = json['uri']?.toString();
    final displayPath = json['displayPath']?.toString();
    return ExistingVault(
      title: title == null || title.isEmpty
          ? _vaultTitleFromPath(displayPath ?? path ?? uri ?? 'База')
          : title,
      path: path,
      uri: uri,
      displayPath: displayPath,
    );
  }
}

String? preferredNewCardTemplateId(
  List<CardTemplate> templates,
  String? lastCreatedTemplateId,
) {
  if (lastCreatedTemplateId != null &&
      templates.any((template) => template.id == lastCreatedTemplateId)) {
    return lastCreatedTemplateId;
  }
  return templates.firstOrNull?.id;
}

String _vaultTitleFromPath(String path) {
  if (path.startsWith('content://')) return 'База';
  final normalized = path.replaceAll('\\', '/');
  final slash = normalized.lastIndexOf('/');
  return slash < 0 ? path : normalized.substring(slash + 1);
}

const palette = [
  PaletteColor('neutral', 'Серый', Color(0xffe7eaee), Color(0xff222831)),
  PaletteColor('blue', 'Синий', Color(0xffd9e6f6), Color(0xff17375f)),
  PaletteColor('green', 'Зеленый', Color(0xffdcebdc), Color(0xff1f4d32)),
  PaletteColor('teal', 'Бирюзовый', Color(0xffd8eceb), Color(0xff1f5052)),
  PaletteColor('violet', 'Фиолетовый', Color(0xffe6def0), Color(0xff4a3568)),
  PaletteColor('red', 'Красный', Color(0xfff2dddc), Color(0xff6a2b2b)),
  PaletteColor('amber', 'Янтарный', Color(0xfff3e7ca), Color(0xff5d4318)),
];

// Retain all stored colour IDs for legacy wallets and imported objects.
const storedTemplateColorPalette = [
  PaletteColor(
    'template_gray',
    'Бледно-серый',
    Color(0xffe8e8e8),
    Color(0xff242424),
  ),
  PaletteColor(
    'template_red',
    'Бледно-красный',
    Color(0xfff8d7da),
    Color(0xff54292d),
  ),
  PaletteColor(
    'template_coral',
    'Бледно-коралловый',
    Color(0xfff9ddd2),
    Color(0xff583329),
  ),
  PaletteColor(
    'template_orange',
    'Бледно-оранжевый',
    Color(0xfffbe5c8),
    Color(0xff583c20),
  ),
  PaletteColor(
    'template_yellow',
    'Бледно-жёлтый',
    Color(0xfffbf3c4),
    Color(0xff51491e),
  ),
  PaletteColor(
    'template_lime',
    'Бледно-салатовый',
    Color(0xffedf5c8),
    Color(0xff414b22),
  ),
  PaletteColor(
    'template_green',
    'Бледно-зелёный',
    Color(0xffdaf1d8),
    Color(0xff294b2a),
  ),
  PaletteColor(
    'template_mint',
    'Бледно-мятный',
    Color(0xffd5f1e3),
    Color(0xff24493a),
  ),
  PaletteColor(
    'template_cyan',
    'Бледно-бирюзовый',
    Color(0xffd5f2f2),
    Color(0xff21494b),
  ),
  PaletteColor(
    'template_sky',
    'Бледно-голубой',
    Color(0xffd8ecfa),
    Color(0xff24445a),
  ),
  PaletteColor(
    'template_blue',
    'Бледно-синий',
    Color(0xffdce4fa),
    Color(0xff293b61),
  ),
  PaletteColor(
    'template_indigo',
    'Бледно-индиго',
    Color(0xffe2dff7),
    Color(0xff39345e),
  ),
  PaletteColor(
    'template_violet',
    'Бледно-фиолетовый',
    Color(0xffeaddf6),
    Color(0xff49335c),
  ),
  PaletteColor(
    'template_pink',
    'Бледно-розовый',
    Color(0xfff5ddf0),
    Color(0xff58344f),
  ),
  PaletteColor(
    'template_rose',
    'Бледно-розово-серый',
    Color(0xfff7e1e8),
    Color(0xff583943),
  ),
  PaletteColor('template_white', 'Белый', Color(0xffffffff), Color(0xff222222)),
];

const templateColorPalette = [
  PaletteColor('template_white', 'Белый', Color(0xffffffff), Color(0xff222222)),
  PaletteColor(
      'template_yellow', 'Бледно-жёлтый', Color(0xfffbf3c4), Color(0xff51491e)),
  PaletteColor(
      'template_green', 'Бледно-зелёный', Color(0xffdaf1d8), Color(0xff294b2a)),
  PaletteColor(
      'template_sky', 'Бледно-голубой', Color(0xffd8ecfa), Color(0xff24445a)),
  PaletteColor(
      'template_red', 'Бледно-красный', Color(0xfff8d7da), Color(0xff54292d)),
  PaletteColor('template_violet', 'Бледно-фиолетовый', Color(0xffeaddf6),
      Color(0xff49335c)),
  PaletteColor(
      'template_gray', 'Бледно-серый', Color(0xffe8e8e8), Color(0xff242424)),
];

const templateIcons = [
  TemplateIcon('key', 'Ключ', '🔑'),
  TemplateIcon('note', 'Заметка', '📝'),
  TemplateIcon('card', 'Банковская карта', '💳'),
  TemplateIcon('id', 'Документ', '🪪'),
  TemplateIcon('server', 'Сервер', '🖥️'),
  TemplateIcon('license', 'Лицензия', '🏷️'),
  TemplateIcon('wifi', 'Wi-Fi', '📶'),
  TemplateIcon('bank', 'Банк', '🏦'),
  TemplateIcon('mail', 'Почта', '✉️'),
  TemplateIcon('shield', 'Защита', '🛡️'),
  TemplateIcon('lock', 'Замок', '🔒'),
  TemplateIcon('unlock', 'Открытый замок', '🔓'),
  TemplateIcon('safe', 'Сейф', '🧰'),
  TemplateIcon('briefcase', 'Портфель', '💼'),
  TemplateIcon('folder', 'Папка', '📁'),
  TemplateIcon('file', 'Файл', '📄'),
  TemplateIcon('bookmark', 'Закладка', '🔖'),
  TemplateIcon('tag', 'Метка', '🏷️'),
  TemplateIcon('receipt', 'Чек', '🧾'),
  TemplateIcon('money', 'Деньги', '💵'),
  TemplateIcon('coin', 'Монеты', '🪙'),
  TemplateIcon('wallet', 'База', '👛'),
  TemplateIcon('chart', 'График', '📈'),
  TemplateIcon('calculator', 'Калькулятор', '🧮'),
  TemplateIcon('home', 'Дом', '🏠'),
  TemplateIcon('car', 'Авто', '🚗'),
  TemplateIcon('plane', 'Самолет', '✈️'),
  TemplateIcon('train', 'Поезд', '🚆'),
  TemplateIcon('passport', 'Паспорт', '🛂'),
  TemplateIcon('ticket', 'Билет', '🎫'),
  TemplateIcon('phone', 'Телефон', '📱'),
  TemplateIcon('desktop', 'Компьютер', '🖥️'),
  TemplateIcon('laptop', 'Ноутбук', '💻'),
  TemplateIcon('printer', 'Принтер', '🖨️'),
  TemplateIcon('keyboard', 'Клавиатура', '⌨️'),
  TemplateIcon('mouse', 'Мышь', '🖱️'),
  TemplateIcon('disk', 'Диск', '💾'),
  TemplateIcon('cd', 'Диск', '💿'),
  TemplateIcon('camera', 'Камера', '📷'),
  TemplateIcon('video', 'Видео', '🎥'),
  TemplateIcon('tv', 'Телевизор', '📺'),
  TemplateIcon('game', 'Игры', '🎮'),
  TemplateIcon('headphones', 'Наушники', '🎧'),
  TemplateIcon('watch', 'Часы', '⌚'),
  TemplateIcon('satellite', 'Связь', '📡'),
  TemplateIcon('globe', 'Сайт', '🌐'),
  TemplateIcon('link', 'Ссылка', '🔗'),
  TemplateIcon('cloud', 'Облако', '☁️'),
  TemplateIcon('database', 'База данных', '🗄️'),
  TemplateIcon('gear', 'Настройки', '⚙️'),
  TemplateIcon('tool', 'Инструмент', '🛠️'),
  TemplateIcon('wrench', 'Ключ', '🔧'),
  TemplateIcon('bug', 'Багтрекер', '🐞'),
  TemplateIcon('code', 'Код', '💻'),
  TemplateIcon('package', 'Пакет', '📦'),
  TemplateIcon('rocket', 'Проект', '🚀'),
  TemplateIcon('lab', 'Лаборатория', '🧪'),
  TemplateIcon('medical', 'Медицина', '⚕️'),
  TemplateIcon('heart', 'Здоровье', '❤️'),
  TemplateIcon('pill', 'Лекарства', '💊'),
  TemplateIcon('school', 'Учеба', '🎓'),
  TemplateIcon('book', 'Книга', '📚'),
  TemplateIcon('pen', 'Ручка', '🖊️'),
  TemplateIcon('clipboard', 'Буфер', '📋'),
  TemplateIcon('calendar', 'Календарь', '📅'),
  TemplateIcon('clock', 'Время', '⏰'),
  TemplateIcon('pin', 'PIN', '📌'),
  TemplateIcon('location', 'Адрес', '📍'),
  TemplateIcon('map', 'Карта', '🗺️'),
  TemplateIcon('house_key', 'Ключи дома', '🗝️'),
  TemplateIcon('building', 'Компания', '🏢'),
  TemplateIcon('shop', 'Магазин', '🏬'),
  TemplateIcon('factory', 'Производство', '🏭'),
  TemplateIcon('hammer', 'Работа', '🔨'),
  TemplateIcon('scales', 'Документы', '⚖️'),
  TemplateIcon('certificate', 'Сертификат', '📜'),
  TemplateIcon('medal', 'Награда', '🏅'),
  TemplateIcon('star', 'Избранное', '⭐'),
  TemplateIcon('warning', 'Важно', '⚠️'),
  TemplateIcon('bell', 'Напоминание', '🔔'),
  TemplateIcon('gift', 'Подарок', '🎁'),
  TemplateIcon('cart', 'Покупки', '🛒'),
  TemplateIcon('food', 'Еда', '🍽️'),
  TemplateIcon('coffee', 'Кофе', '☕'),
  TemplateIcon('hotel', 'Отель', '🏨'),
  TemplateIcon('taxi', 'Такси', '🚕'),
  TemplateIcon('fuel', 'Топливо', '⛽'),
  TemplateIcon('bicycle', 'Велосипед', '🚲'),
  TemplateIcon('ship', 'Корабль', '🚢'),
  TemplateIcon('anchor', 'Якорь', '⚓'),
  TemplateIcon('crypto', 'Крипто', '₿'),
  TemplateIcon('diamond', 'Ценности', '💎'),
  TemplateIcon('gem', 'Драгоценности', '💍'),
  TemplateIcon('mailbox', 'Почтовый ящик', '📫'),
  TemplateIcon('inbox', 'Входящие', '📥'),
  TemplateIcon('outbox', 'Исходящие', '📤'),
  TemplateIcon('chat', 'Чат', '💬'),
  TemplateIcon('contact', 'Контакт', '👤'),
  TemplateIcon('group', 'Группа', '👥'),
  TemplateIcon('family', 'Семья', '👪'),
  TemplateIcon('fingerprint', 'Биометрия', '🫆'),
  TemplateIcon('magnifier', 'Поиск', '🔎'),
  TemplateIcon('battery', 'Питание', '🔋'),
  TemplateIcon('plug', 'Подключение', '🔌'),
  TemplateIcon('fire', 'Срочно', '🔥'),
  TemplateIcon('snowflake', 'Архив', '❄️'),
  TemplateIcon('plant', 'Сад', '🌱'),
  TemplateIcon('tree', 'Участок', '🌳'),
  TemplateIcon('sun', 'Свет', '☀️'),
  TemplateIcon('moon', 'Ночь', '🌙'),
  TemplateIcon('umbrella', 'Страховка', '☂️'),
  TemplateIcon('magnet', 'Магнит', '🧲'),
  TemplateIcon('dna', 'Данные', '🧬'),
  TemplateIcon('microchip', 'Чип', '🔬'),
  TemplateIcon('qr', 'QR', '▪️'),
  TemplateIcon('check', 'Проверено', '✅'),
  TemplateIcon('cross', 'Ошибка', '❌'),
  TemplateIcon('plus', 'Дополнительно', '➕'),
  TemplateIcon('minus', 'Вычет', '➖'),
  TemplateIcon('question', 'Вопрос', '❓'),
  TemplateIcon('info', 'Информация', 'ℹ️'),
];

const templateIconGlyphs = {
  'key': Icons.vpn_key_outlined,
  'note': Icons.notes_outlined,
  'card': Icons.credit_card,
  'id': Icons.badge_outlined,
  'server': Icons.dns_outlined,
  'license': Icons.sell_outlined,
  'wifi': Icons.wifi,
  'bank': Icons.account_balance,
  'mail': Icons.mail_outline,
  'shield': Icons.security,
  'lock': Icons.lock_outline,
  'unlock': Icons.lock_open,
  'safe': Icons.inventory_2_outlined,
  'briefcase': Icons.business_center_outlined,
  'folder': Icons.folder_outlined,
  'file': Icons.insert_drive_file_outlined,
  'bookmark': Icons.bookmark_border,
  'tag': Icons.label_outline,
  'receipt': Icons.receipt_long,
  'money': Icons.attach_money,
  'coin': Icons.monetization_on_outlined,
  'wallet': Icons.account_balance_wallet_outlined,
  'chart': Icons.trending_up,
  'calculator': Icons.calculate_outlined,
  'home': Icons.home_outlined,
  'car': Icons.directions_car,
  'plane': Icons.flight_takeoff,
  'train': Icons.train,
  'passport': Icons.assignment_ind_outlined,
  'ticket': Icons.confirmation_number_outlined,
  'phone': Icons.phone_iphone,
  'desktop': Icons.desktop_windows,
  'laptop': Icons.laptop_mac,
  'printer': Icons.print,
  'keyboard': Icons.keyboard,
  'mouse': Icons.mouse,
  'disk': Icons.save,
  'cd': Icons.album,
  'camera': Icons.photo_camera,
  'video': Icons.videocam,
  'tv': Icons.tv,
  'game': Icons.sports_esports,
  'headphones': Icons.headphones,
  'watch': Icons.watch,
  'satellite': Icons.settings_input_antenna,
  'globe': Icons.public,
  'link': Icons.link,
  'cloud': Icons.cloud_outlined,
  'database': Icons.storage,
  'gear': Icons.settings,
  'tool': Icons.construction,
  'wrench': Icons.build,
  'bug': Icons.bug_report_outlined,
  'code': Icons.code,
  'package': Icons.inventory_2,
  'rocket': Icons.rocket_launch,
  'lab': Icons.science,
  'medical': Icons.medical_services,
  'heart': Icons.favorite_border,
  'pill': Icons.medication,
  'school': Icons.school,
  'book': Icons.menu_book,
  'pen': Icons.edit,
  'clipboard': Icons.assignment,
  'calendar': Icons.calendar_month,
  'clock': Icons.schedule,
  'pin': Icons.push_pin,
  'location': Icons.place,
  'map': Icons.map_outlined,
  'house_key': Icons.key,
  'building': Icons.business,
  'shop': Icons.local_mall,
  'factory': Icons.factory,
  'hammer': Icons.hardware,
  'scales': Icons.balance,
  'certificate': Icons.workspace_premium,
  'medal': Icons.emoji_events,
  'star': Icons.star_border,
  'warning': Icons.warning_amber,
  'bell': Icons.notifications_none,
  'gift': Icons.card_giftcard,
  'cart': Icons.shopping_cart,
  'food': Icons.restaurant,
  'coffee': Icons.local_cafe,
  'hotel': Icons.hotel,
  'taxi': Icons.local_taxi,
  'fuel': Icons.local_gas_station,
  'bicycle': Icons.directions_bike,
  'ship': Icons.directions_boat,
  'anchor': Icons.anchor,
  'crypto': Icons.currency_bitcoin,
  'diamond': Icons.diamond_outlined,
  'gem': Icons.diamond,
  'mailbox': Icons.markunread_mailbox_outlined,
  'inbox': Icons.move_to_inbox,
  'outbox': Icons.outbox,
  'chat': Icons.chat_bubble_outline,
  'contact': Icons.person_outline,
  'group': Icons.group_outlined,
  'family': Icons.family_restroom,
  'fingerprint': Icons.fingerprint,
  'magnifier': Icons.search,
  'battery': Icons.battery_full,
  'plug': Icons.power,
  'fire': Icons.local_fire_department,
  'snowflake': Icons.ac_unit,
  'plant': Icons.grass,
  'tree': Icons.park,
  'sun': Icons.wb_sunny,
  'moon': Icons.dark_mode,
  'umbrella': Icons.beach_access,
  'magnet': Icons.tungsten,
  'dna': Icons.biotech,
  'microchip': Icons.memory,
  'qr': Icons.qr_code,
  'check': Icons.check_circle_outline,
  'cross': Icons.cancel_outlined,
  'plus': Icons.add_circle_outline,
  'minus': Icons.remove_circle_outline,
  'question': Icons.help_outline,
  'info': Icons.info_outline,
};

List<CardTemplate> builtInTemplates() => const [
      CardTemplate(
        id: 'tpl_password',
        name: 'Пароль',
        iconId: 'key',
        colorId: 'blue',
        builtIn: true,
        fields: [
          FieldDefinition(id: 'username', label: 'Логин', type: 'username'),
          FieldDefinition(
            id: 'password',
            label: 'Пароль',
            type: 'password',
            required: true,
            secret: true,
          ),
          FieldDefinition(id: 'url', label: 'Сайт', type: 'url'),
          FieldDefinition(
              id: 'notes', label: 'Заметки', type: 'multiline_note'),
        ],
      ),
      CardTemplate(
        id: 'tpl_note',
        name: 'Защищенная заметка',
        iconId: 'note',
        colorId: 'neutral',
        builtIn: true,
        fields: [
          FieldDefinition(
            id: 'note',
            label: 'Текст заметки',
            type: 'multiline_note',
            required: true,
          ),
        ],
      ),
      CardTemplate(
        id: 'tpl_payment_card',
        name: 'Банковская карта',
        iconId: 'card',
        colorId: 'teal',
        builtIn: true,
        fields: [
          FieldDefinition(id: 'holder', label: 'Владелец карты', type: 'text'),
          FieldDefinition(
            id: 'number',
            label: 'Номер карты',
            type: 'custom_secret',
            required: true,
          ),
          FieldDefinition(id: 'expires', label: 'Действует до', type: 'date'),
          FieldDefinition(
              id: 'cvv', label: 'CVV', type: 'password', secret: true),
        ],
      ),
      CardTemplate(
        id: 'tpl_identity',
        name: 'Документ',
        iconId: 'id',
        colorId: 'violet',
        builtIn: true,
        fields: [
          FieldDefinition(
            id: 'full_name',
            label: 'ФИО',
            type: 'text',
            required: true,
          ),
          FieldDefinition(
            id: 'document_number',
            label: 'Номер документа',
            type: 'custom_secret',
            required: true,
          ),
          FieldDefinition(id: 'issued_at', label: 'Дата выдачи', type: 'date'),
          FieldDefinition(
              id: 'notes', label: 'Заметки', type: 'multiline_note'),
        ],
      ),
      CardTemplate(
        id: 'tpl_server',
        name: 'Доступ к серверу',
        iconId: 'server',
        colorId: 'green',
        builtIn: true,
        fields: [
          FieldDefinition(
              id: 'host', label: 'Хост', type: 'url', required: true),
          FieldDefinition(
            id: 'username',
            label: 'Пользователь',
            type: 'username',
            required: true,
          ),
          FieldDefinition(
            id: 'password',
            label: 'Пароль или фраза ключа',
            type: 'password',
            secret: true,
          ),
          FieldDefinition(
              id: 'notes', label: 'Заметки', type: 'multiline_note'),
        ],
      ),
      CardTemplate(
        id: 'tpl_license',
        name: 'Лицензия ПО',
        iconId: 'license',
        colorId: 'amber',
        builtIn: true,
        fields: [
          FieldDefinition(
            id: 'product',
            label: 'Продукт',
            type: 'text',
            required: true,
          ),
          FieldDefinition(
            id: 'license_key',
            label: 'Лицензионный ключ',
            type: 'custom_secret',
            required: true,
          ),
          FieldDefinition(id: 'email', label: 'Email аккаунта', type: 'email'),
        ],
      ),
      CardTemplate(
        id: 'tpl_wifi',
        name: 'Wi-Fi',
        iconId: 'wifi',
        colorId: 'green',
        builtIn: true,
        fields: [
          FieldDefinition(
            id: 'ssid',
            label: 'Название сети',
            type: 'text',
            required: true,
          ),
          FieldDefinition(
            id: 'password',
            label: 'Пароль Wi-Fi',
            type: 'password',
            required: true,
            secret: true,
          ),
          FieldDefinition(id: 'security', label: 'Тип защиты', type: 'text'),
        ],
      ),
      CardTemplate(
        id: 'tpl_bank_account',
        name: 'Банковский счет',
        iconId: 'bank',
        colorId: 'blue',
        builtIn: true,
        fields: [
          FieldDefinition(
              id: 'bank', label: 'Банк', type: 'text', required: true),
          FieldDefinition(
            id: 'account',
            label: 'Номер счета',
            type: 'custom_secret',
            required: true,
          ),
          FieldDefinition(
            id: 'login',
            label: 'Логин интернет-банка',
            type: 'username',
          ),
          FieldDefinition(
            id: 'password',
            label: 'Пароль интернет-банка',
            type: 'password',
            secret: true,
          ),
        ],
      ),
      CardTemplate(
        id: 'tpl_email_account',
        name: 'Email аккаунт',
        iconId: 'mail',
        colorId: 'green',
        builtIn: true,
        fields: [
          FieldDefinition(
            id: 'email',
            label: 'Email',
            type: 'email',
            required: true,
          ),
          FieldDefinition(
            id: 'password',
            label: 'Пароль',
            type: 'password',
            required: true,
            secret: true,
          ),
          FieldDefinition(
              id: 'recovery', label: 'Резервная почта', type: 'email'),
          FieldDefinition(
              id: 'notes', label: 'Заметки', type: 'multiline_note'),
        ],
      ),
      CardTemplate(
        id: 'tpl_api_key',
        name: 'API ключ',
        iconId: 'code',
        colorId: 'violet',
        builtIn: true,
        fields: [
          FieldDefinition(
            id: 'service',
            label: 'Сервис',
            type: 'text',
            required: true,
          ),
          FieldDefinition(id: 'url', label: 'Панель', type: 'url'),
          FieldDefinition(
            id: 'token',
            label: 'Токен',
            type: 'custom_secret',
            required: true,
          ),
          FieldDefinition(
            id: 'notes',
            label: 'Права и ограничения',
            type: 'multiline_note',
          ),
        ],
      ),
      CardTemplate(
        id: 'tpl_crypto_wallet',
        name: 'Криптобаза',
        iconId: 'crypto',
        colorId: 'amber',
        builtIn: true,
        fields: [
          FieldDefinition(id: 'wallet', label: 'Название базы', type: 'text'),
          FieldDefinition(id: 'address', label: 'Адрес', type: 'text'),
          FieldDefinition(
            id: 'seed',
            label: 'Seed-фраза',
            type: 'custom_secret',
            required: true,
          ),
          FieldDefinition(id: 'pin', label: 'PIN', type: 'password'),
          FieldDefinition(
              id: 'notes', label: 'Заметки', type: 'multiline_note'),
        ],
      ),
      CardTemplate(
        id: 'tpl_contact',
        name: 'Контакт',
        iconId: 'contact',
        colorId: 'neutral',
        builtIn: true,
        fields: [
          FieldDefinition(id: 'name', label: 'Имя', type: 'text'),
          FieldDefinition(id: 'phone', label: 'Телефон', type: 'phone'),
          FieldDefinition(id: 'email', label: 'Email', type: 'email'),
          FieldDefinition(
              id: 'address', label: 'Адрес', type: 'multiline_note'),
        ],
      ),
      CardTemplate(
        id: 'tpl_subscription',
        name: 'Подписка',
        iconId: 'ticket',
        colorId: 'blue',
        builtIn: true,
        fields: [
          FieldDefinition(
            id: 'service',
            label: 'Сервис',
            type: 'text',
            required: true,
          ),
          FieldDefinition(id: 'login', label: 'Логин', type: 'username'),
          FieldDefinition(id: 'renewal', label: 'Дата продления', type: 'date'),
          FieldDefinition(id: 'price', label: 'Стоимость', type: 'number'),
          FieldDefinition(
              id: 'notes', label: 'Условия', type: 'multiline_note'),
        ],
      ),
      CardTemplate(
        id: 'tpl_insurance',
        name: 'Страховка',
        iconId: 'umbrella',
        colorId: 'teal',
        builtIn: true,
        fields: [
          FieldDefinition(
            id: 'company',
            label: 'Компания',
            type: 'text',
            required: true,
          ),
          FieldDefinition(
            id: 'policy',
            label: 'Номер полиса',
            type: 'custom_secret',
            required: true,
          ),
          FieldDefinition(id: 'valid_to', label: 'Действует до', type: 'date'),
          FieldDefinition(
              id: 'phone', label: 'Телефон поддержки', type: 'phone'),
          FieldDefinition(
              id: 'notes', label: 'Условия', type: 'multiline_note'),
        ],
      ),
      CardTemplate(
        id: 'tpl_travel',
        name: 'Поездка',
        iconId: 'plane',
        colorId: 'violet',
        builtIn: true,
        fields: [
          FieldDefinition(id: 'carrier', label: 'Перевозчик', type: 'text'),
          FieldDefinition(id: 'booking', label: 'Бронь/PNR', type: 'text'),
          FieldDefinition(id: 'date', label: 'Дата', type: 'date'),
          FieldDefinition(
              id: 'document', label: 'Документ', type: 'custom_secret'),
          FieldDefinition(
              id: 'notes', label: 'Заметки', type: 'multiline_note'),
        ],
      ),
      CardTemplate(
        id: 'tpl_home_access',
        name: 'Домашний доступ',
        iconId: 'house_key',
        colorId: 'green',
        builtIn: true,
        fields: [
          FieldDefinition(id: 'object', label: 'Объект', type: 'text'),
          FieldDefinition(id: 'code', label: 'Код доступа', type: 'password'),
          FieldDefinition(id: 'contact', label: 'Контакт', type: 'phone'),
          FieldDefinition(
              id: 'notes', label: 'Инструкции', type: 'multiline_note'),
        ],
      ),
    ];

PaletteColor colorById(String id) {
  for (final color in [...palette, ...storedTemplateColorPalette]) {
    if (color.id == id) return color;
  }
  return palette.first;
}

int paletteColorToSpb(String colorId) =>
    colorById(colorId).bg.toARGB32() & 0x00ffffff;

String spbColorToPaletteId(int color) {
  final normalized = color & 0x00ffffff;
  if (normalized == 0xffffff) return 'neutral';
  var best = palette.first;
  var bestDistance = 1 << 62;
  for (final candidate in palette) {
    final value = candidate.bg.toARGB32() & 0x00ffffff;
    final dr = ((normalized >> 16) & 0xff) - ((value >> 16) & 0xff);
    final dg = ((normalized >> 8) & 0xff) - ((value >> 8) & 0xff);
    final db = (normalized & 0xff) - (value & 0xff);
    final distance = dr * dr + dg * dg + db * db;
    if (distance < bestDistance) {
      best = candidate;
      bestDistance = distance;
    }
  }
  return best.id;
}

String spbTemplateColorToPaletteId(int color) {
  final normalized = color & 0x00ffffff;
  for (final candidate in storedTemplateColorPalette) {
    if ((candidate.bg.toARGB32() & 0x00ffffff) == normalized) {
      return candidate.id;
    }
  }
  return spbColorToPaletteId(color);
}

/// Цвет для отрисовки карточки: если известен точный RGB из SPB Wallet
/// (`item.spbColor`), используется он напрямую, без округления до одного из
/// 7 пресетов палитры. Иначе — прежнее поведение через colorId/пресет.
PaletteColor itemDisplayColor(SecretItem item, CardTemplate template) {
  final rawColor = item.spbColor;
  if (rawColor == null) {
    return colorById(item.colorId.isEmpty ? template.colorId : item.colorId);
  }
  final bg = Color(0xff000000 | (rawColor & 0x00ffffff));
  final fg =
      bg.computeLuminance() > 0.55 ? const Color(0xff222831) : Colors.white;
  return PaletteColor('custom', 'Свой цвет', bg, fg);
}

TemplateIcon iconById(String id) => templateIcons.firstWhere(
      (icon) => icon.id == id,
      orElse: () => templateIcons.first,
    );

IconData templateIconGlyph(String id) =>
    templateIconGlyphs[id] ?? Icons.vpn_key_outlined;

Color templatePictogramColor(String colorId) {
  return pictogramColorForBackground(colorById(colorId).bg);
}

Color pictogramColorForBackground(Color background) {
  return Color.lerp(background, Colors.black, 0.20)!;
}

Color categoryPictogramColor(String? colorId) => pictogramColorForBackground(
      colorById(colorId == null || colorId.isEmpty ? 'template_gray' : colorId)
          .bg,
    );

Color itemPictogramColor(SecretItem item, CardTemplate template) =>
    pictogramColorForBackground(itemDisplayColor(item, template).bg);

Color templateDisplayBackground(CardTemplate template) =>
    template.spbColor == null
        ? colorById(template.colorId).bg
        : Color(0xff000000 | (template.spbColor! & 0x00ffffff));

PaletteColor templateDisplayColor(CardTemplate template) =>
    template.spbColor == null
        ? colorById(template.colorId)
        : PaletteColor('custom', 'Свой цвет',
            templateDisplayBackground(template), Colors.white);

Color templateDisplayPictogramColor(CardTemplate template) =>
    pictogramColorForBackground(templateDisplayBackground(template));

Widget templateIconWidget(
  String id, {
  double size = 20,
  Color? color,
  bool scaleOriginalToFit = false,
}) {
  final embeddedBytes = spbEmbeddedIconPngs[id.toUpperCase()];
  if (embeddedBytes != null) {
    return Image.memory(
      embeddedBytes,
      width: size,
      height: size,
      fit: BoxFit.contain,
      filterQuality: FilterQuality.medium,
      errorBuilder: (_, __, ___) =>
          Icon(Icons.vpn_key_outlined, size: size, color: color),
    );
  }
  final originalAsset = spbPngIconAsset(id);
  if (originalAsset != null) {
    if (scaleOriginalToFit) {
      return spbPackedImage(
        originalAsset,
        width: size,
        height: size,
        fit: BoxFit.contain,
        filterQuality: FilterQuality.medium,
        fallback: Icon(Icons.vpn_key_outlined, size: size, color: color),
      );
    }
    // Original SPB Wallet icons occupy a 64x64 box. Do not scale them down to
    // the Material icon size requested by compact callers; the owner's
    // replacement "Базовые" pictures are 128x128 and are fitted into the box.
    return SizedBox(
      width: 64,
      height: 64,
      child: spbPackedImage(
        originalAsset,
        width: 64,
        height: 64,
        fit: BoxFit.contain,
        filterQuality: FilterQuality.medium,
        fallback: Icon(Icons.vpn_key_outlined, size: size, color: color),
      ),
    );
  }
  return Icon(templateIconGlyph(id), size: size, color: color);
}

String registerEmbeddedIcon(Uint8List bytes) {
  final id = SpbWalletDatabase.makeId();
  spbEmbeddedIconPngs[id.toUpperCase()] = bytes;
  return id;
}

Uint8List normalizeUserIconPng(image.Image source, {int size = 128}) {
  final scale = min(size / source.width, size / source.height);
  final width = max(1, (source.width * scale).round());
  final height = max(1, (source.height * scale).round());
  final resized = image.copyResize(
    source,
    width: width,
    height: height,
    interpolation: image.Interpolation.cubic,
  );
  final canvas = image.Image(width: size, height: size, numChannels: 4);
  final offsetX = (size - width) ~/ 2;
  final offsetY = (size - height) ~/ 2;
  final radius = max(1, (min(width, height) * 0.10).round());
  final cornerCenter = radius - 0.5;
  final radiusSquared = radius * radius;

  for (final pixel in resized) {
    final x = pixel.x;
    final y = pixel.y;
    final cornerX = x < radius
        ? cornerCenter
        : x >= width - radius
            ? width - radius - 0.5
            : null;
    final cornerY = y < radius
        ? cornerCenter
        : y >= height - radius
            ? height - radius - 0.5
            : null;
    final outsideRoundedCorner = cornerX != null &&
        cornerY != null &&
        ((x - cornerX) * (x - cornerX) + (y - cornerY) * (y - cornerY) >
            radiusSquared);
    final alpha = outsideRoundedCorner ? 0 : pixel.a.toInt();
    canvas.setPixelRgba(
      offsetX + x,
      offsetY + y,
      alpha == 0 ? 0 : pixel.r,
      alpha == 0 ? 0 : pixel.g,
      alpha == 0 ? 0 : pixel.b,
      alpha,
    );
  }
  return Uint8List.fromList(image.encodePng(canvas));
}

Uint8List normalizeDroppedIconPng(image.Image source, {int maxSide = 128}) =>
    normalizeUserIconPng(source, size: maxSide);

image.Image? decodeUserIconImage(Uint8List bytes) {
  try {
    final ico = image.IcoDecoder().decodeImageLargest(bytes);
    if (ico != null) return ico;
  } catch (_) {}
  return image.decodeImage(bytes);
}

String pngIconFileName(String originalName) {
  final baseName = originalName.replaceFirst(RegExp(r'\.[^.]+$'), '').trim();
  return '${baseName.isEmpty ? 'icon' : baseName}.png';
}

typedef AndroidDropFile = ({String path, String name});

class _AndroidDropRegistration {
  const _AndroidDropRegistration({
    required this.regionKey,
    required this.onHover,
    required this.onDrop,
  });

  final GlobalKey regionKey;
  final ValueChanged<bool> onHover;
  final Future<void> Function(List<AndroidDropFile> files) onDrop;
}

class _AndroidExternalDropRegistry {
  _AndroidExternalDropRegistry._();

  static final instance = _AndroidExternalDropRegistry._();
  final Map<Object, _AndroidDropRegistration> _registrations = {};

  void register(Object token, _AndroidDropRegistration registration) {
    final wasEmpty = _registrations.isEmpty;
    _registrations[token] = registration;
    if (wasEmpty) {
      androidAttachmentDropChannel.setMethodCallHandler(_handleCall);
      unawaited(
        androidAttachmentDropChannel.invokeMethod<void>('setEnabled', true),
      );
    }
  }

  void unregister(Object token) {
    _registrations.remove(token);
    if (_registrations.isEmpty) {
      unawaited(
        androidAttachmentDropChannel.invokeMethod<void>('setEnabled', false),
      );
      androidAttachmentDropChannel.setMethodCallHandler(null);
    }
  }

  bool _contains(_AndroidDropRegistration registration, Offset position) {
    return activeGlobalRectForKey(registration.regionKey)?.contains(position) ??
        false;
  }

  Future<void> _handleCall(MethodCall call) async {
    if (call.arguments is! Map || _registrations.isEmpty) return;
    final arguments = Map<Object?, Object?>.from(call.arguments as Map);
    final registrations = _registrations.values.toList(growable: false);
    final context = registrations
        .map((entry) => entry.regionKey.currentContext)
        .where((context) => activeRenderBox(context) != null)
        .firstOrNull;
    if (context == null) return;
    final pixelRatio = View.maybeOf(context)?.devicePixelRatio;
    if (pixelRatio == null) return;
    final position = Offset(
      ((arguments['x'] as num?)?.toDouble() ?? -1) / pixelRatio,
      ((arguments['y'] as num?)?.toDouble() ?? -1) / pixelRatio,
    );
    final active = [
      for (final entry in registrations)
        if (_contains(entry, position)) entry,
    ];
    if (call.method == 'dragEntered' || call.method == 'dragUpdated') {
      for (final entry in registrations) {
        entry.onHover(active.contains(entry));
      }
      return;
    }
    if (call.method == 'dragExited') {
      for (final entry in registrations) {
        entry.onHover(false);
      }
      return;
    }
    if (call.method != 'drop') return;
    for (final entry in registrations) {
      entry.onHover(false);
    }
    final files = <AndroidDropFile>[];
    final rawFiles = arguments['files'];
    if (rawFiles is List) {
      for (final rawFile in rawFiles) {
        if (rawFile is! Map) continue;
        final file = Map<Object?, Object?>.from(rawFile);
        final path = file['path'] as String?;
        if (path == null) continue;
        files.add((path: path, name: file['name'] as String? ?? 'attachment'));
      }
    }
    try {
      if (active.isNotEmpty) await active.first.onDrop(files);
    } finally {
      for (final file in files) {
        try {
          final cached = File(file.path);
          if (await cached.exists()) await cached.delete();
        } catch (_) {}
      }
    }
  }
}

class AndroidExternalDropTarget extends StatefulWidget {
  const AndroidExternalDropTarget({
    required this.child,
    required this.onHover,
    required this.onDrop,
    super.key,
  });

  final Widget child;
  final ValueChanged<bool> onHover;
  final Future<void> Function(List<AndroidDropFile> files) onDrop;

  @override
  State<AndroidExternalDropTarget> createState() =>
      _AndroidExternalDropTargetState();
}

class _AndroidExternalDropTargetState extends State<AndroidExternalDropTarget> {
  final GlobalKey regionKey = GlobalKey();
  bool registered = false;

  void registerDropTarget() {
    _AndroidExternalDropRegistry.instance.register(
      this,
      _AndroidDropRegistration(
        regionKey: regionKey,
        onHover: widget.onHover,
        onDrop: widget.onDrop,
      ),
    );
    registered = true;
  }

  void unregisterDropTarget() {
    if (!registered) return;
    _AndroidExternalDropRegistry.instance.unregister(this);
    registered = false;
  }

  @override
  void initState() {
    super.initState();
    registerDropTarget();
  }

  @override
  void activate() {
    super.activate();
    registerDropTarget();
  }

  @override
  void deactivate() {
    unregisterDropTarget();
    super.deactivate();
  }

  @override
  void didUpdateWidget(AndroidExternalDropTarget oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (registered) registerDropTarget();
  }

  @override
  void dispose() {
    unregisterDropTarget();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      SizedBox(key: regionKey, child: widget.child);
}

class ExternalImageDropTarget extends StatefulWidget {
  const ExternalImageDropTarget({
    required this.child,
    required this.onImage,
    this.enableClipboardPaste = false,
    super.key,
  });

  final Widget child;
  final FutureOr<void> Function(Uint8List pngBytes, String fileName) onImage;
  final bool enableClipboardPaste;

  @override
  State<ExternalImageDropTarget> createState() =>
      _ExternalImageDropTargetState();
}

class _ExternalImageDropTargetState extends State<ExternalImageDropTarget> {
  bool hovering = false;

  void setHovering(bool value) {
    if (mounted && hovering != value) setState(() => hovering = value);
  }

  Future<void> acceptBytes(Uint8List bytes, String sourceName) async {
    try {
      final decoded = decodeUserIconImage(bytes);
      if (decoded == null) {
        throw const FormatException('Формат изображения не поддерживается.');
      }
      await widget.onImage(
        normalizeDroppedIconPng(decoded),
        pngIconFileName(sourceName),
      );
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Не удалось загрузить изображение: $error')),
      );
    }
  }

  Future<void> acceptWindowsDrop(List<DropItem> files) async {
    setHovering(false);
    for (final file in files) {
      try {
        final bytes = await file.readAsBytes();
        if (bytes.isEmpty) continue;
        await acceptBytes(bytes, file.name);
        return;
      } catch (_) {}
    }
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
            content: Text('Перетащите поддерживаемый файл изображения.')),
      );
    }
  }

  Future<void> acceptAndroidDrop(List<AndroidDropFile> files) async {
    setHovering(false);
    for (final file in files) {
      try {
        final bytes = await File(file.path).readAsBytes();
        if (bytes.isEmpty) continue;
        await acceptBytes(bytes, file.name);
        return;
      } catch (_) {}
    }
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
            content: Text('Перетащите поддерживаемый файл изображения.')),
      );
    }
  }

  Future<void> showPasteMenu(Offset globalPosition) async {
    Uint8List? clipboardBitmap;
    try {
      clipboardBitmap =
          await windowChannel.invokeMethod<Uint8List>('readClipboardImage');
    } catch (_) {
      return;
    }
    if (!mounted || clipboardBitmap == null || clipboardBitmap.isEmpty) return;
    final overlay = Overlay.of(context).context.findRenderObject() as RenderBox;
    final selected = await showSkinMenu<String>(
      context: context,
      position: RelativeRect.fromRect(
        overlay.globalToLocal(globalPosition) & Size.zero,
        Offset.zero & overlay.size,
      ),
      items: const [
        PopupMenuItem<String>(
            value: 'paste',
            child: ContextMenuLabel('Paste', icon: Icons.content_paste)),
      ],
    );
    if (selected != 'paste' || !mounted) return;
    final now = DateTime.now();
    String twoDigits(int value) => value.toString().padLeft(2, '0');
    final fileName =
        '${now.year}-${twoDigits(now.month)}-${twoDigits(now.day)}-'
        '${twoDigits(now.hour)}-${twoDigits(now.minute)}.png';
    await acceptBytes(clipboardBitmap, fileName);
  }

  @override
  Widget build(BuildContext context) {
    Widget result = Stack(
      fit: StackFit.passthrough,
      children: [
        widget.child,
        if (hovering)
          Positioned.fill(
            child: IgnorePointer(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: const Color(0x33266fd5),
                  border: Border.all(color: const Color(0xff266fd5), width: 3),
                  borderRadius: BorderRadius.circular(5),
                ),
              ),
            ),
          ),
      ],
    );
    final clipboardPastePlatform =
        Platform.isWindows || Platform.isLinux || Platform.isAndroid;
    if (clipboardPastePlatform && widget.enableClipboardPaste) {
      result = GestureDetector(
        behavior: HitTestBehavior.translucent,
        onSecondaryTapDown: (details) => showPasteMenu(details.globalPosition),
        onLongPressStart: (details) => showPasteMenu(details.globalPosition),
        child: result,
      );
    }
    if (Platform.isWindows) {
      result = DropTarget(
        onDragEntered: (_) => setHovering(true),
        onDragExited: (_) => setHovering(false),
        onDragDone: (details) => acceptWindowsDrop(details.files),
        child: result,
      );
    } else if (Platform.isAndroid) {
      result = AndroidExternalDropTarget(
        onHover: setHovering,
        onDrop: acceptAndroidDrop,
        child: result,
      );
    }
    return result;
  }
}

Future<({Uint8List bytes, String fileName})?> pickUserIconFile(
  BuildContext context,
) async {
  try {
    final picked = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: const [
        'png',
        'ico',
        'jpg',
        'jpeg',
        'bmp',
        'gif',
        'webp',
        'svg',
      ],
      withData: true,
    );
    final file = picked?.files.single;
    if (file == null) return null;
    Uint8List? bytes = file.bytes;
    if ((bytes == null || bytes.isEmpty) && file.path != null) {
      bytes = await File(file.path!).readAsBytes();
    }
    if (bytes == null || bytes.isEmpty) {
      throw const FormatException('Выбранный файл пуст или недоступен.');
    }
    final pngBytes = await decodeIconFileToPng(bytes, file.name);
    final baseName = file.name.replaceFirst(RegExp(r'\.[^.]+$'), '');
    final fileName = '${baseName.isEmpty ? 'icon' : baseName}.png';
    if (!context.mounted) return null;
    final confirmed = await showUserIconUploadConfirmation(
      context,
      bytes: pngBytes,
      fileName: fileName,
    );
    if (!confirmed) return null;
    return (bytes: pngBytes, fileName: fileName);
  } catch (error) {
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Не удалось загрузить изображение: $error')),
      );
    }
    return null;
  }
}

Future<Uint8List> decodeIconFileToPng(Uint8List bytes, String fileName) async {
  if (fileName.toLowerCase().endsWith('.svg')) {
    final picture = await vg.loadPicture(SvgBytesLoader(bytes), null);
    try {
      if (picture.size.isEmpty) {
        throw const FormatException('SVG не имеет размера');
      }
      const dimension = 128;
      final scale =
          min(dimension / picture.size.width, dimension / picture.size.height);
      final recorder = ui.PictureRecorder();
      final canvas = ui.Canvas(recorder);
      canvas.translate((dimension - picture.size.width * scale) / 2,
          (dimension - picture.size.height * scale) / 2);
      canvas.scale(scale);
      canvas.drawPicture(picture.picture);
      final scaled = recorder.endRecording();
      try {
        final raster = await scaled.toImage(dimension, dimension);
        try {
          final png = await raster.toByteData(format: ui.ImageByteFormat.png);
          if (png == null) {
            throw const FormatException('Не удалось прочитать SVG');
          }
          return png.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes);
        } finally {
          raster.dispose();
        }
      } finally {
        scaled.dispose();
      }
    } finally {
      picture.picture.dispose();
    }
  }
  image.Image? decoded;
  try {
    decoded = image.IcoDecoder().decodeImageLargest(bytes);
  } catch (_) {
    // The selected file can be a regular bitmap rather than ICO.
  }
  decoded ??= image.decodeImage(bytes);
  if (decoded == null) {
    throw const FormatException('Формат изображения не поддерживается.');
  }
  return normalizeUserIconPng(decoded);
}

Future<bool> showUserIconUploadConfirmation(
  BuildContext context, {
  required Uint8List bytes,
  required String fileName,
}) async {
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      key: const Key('iconUploadConfirmationDialog'),
      shape: skinAlertShape(context, 4),
      title: const Text('Загрузить иконку'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 136,
            height: 136,
            padding: const EdgeInsets.all(4),
            decoration: BoxDecoration(
              color: skinFrameFill(context),
              border: Border.all(color: skinFrameEdge(context)),
              borderRadius: BorderRadius.circular(5),
            ),
            child: Image.memory(bytes, fit: BoxFit.contain),
          ),
          const SizedBox(height: 10),
          Text(
            fileName,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.center,
          ),
        ],
      ),
      actionsPadding: const EdgeInsets.fromLTRB(24, 8, 24, 20),
      actions: [
        SpbGradientActionButton(
          key: const Key('confirmIconUploadButton'),
          icon: Icons.check,
          tooltip: 'Загрузить иконку',
          colors: const [Color(0xff43a047), Color(0xff1b5e20)],
          onTap: () => Navigator.pop(dialogContext, true),
        ),
        const SizedBox(width: 8),
        SpbGradientActionButton(
          key: const Key('cancelIconUploadButton'),
          icon: Icons.close,
          tooltip: 'Отмена',
          colors: const [Color(0xffd32b31), Color(0xff7f0609)],
          onTap: () => Navigator.pop(dialogContext, false),
        ),
      ],
    ),
  );
  return confirmed == true;
}

String attachmentMimeType(String fileName) {
  final lower = fileName.toLowerCase();
  if (lower.endsWith('.png')) return 'image/png';
  if (lower.endsWith('.jpg') || lower.endsWith('.jpeg')) return 'image/jpeg';
  if (lower.endsWith('.gif')) return 'image/gif';
  if (lower.endsWith('.webp')) return 'image/webp';
  if (lower.endsWith('.bmp')) return 'image/bmp';
  if (lower.endsWith('.pdf')) return 'application/pdf';
  if (lower.endsWith('.doc')) return 'application/msword';
  if (lower.endsWith('.docx')) {
    return 'application/vnd.openxmlformats-officedocument.wordprocessingml.document';
  }
  if (lower.endsWith('.xls')) return 'application/vnd.ms-excel';
  if (lower.endsWith('.xlsx')) {
    return 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet';
  }
  if (lower.endsWith('.odt')) {
    return 'application/vnd.oasis.opendocument.text';
  }
  if (lower.endsWith('.ods')) {
    return 'application/vnd.oasis.opendocument.spreadsheet';
  }
  if (lower.endsWith('.rtf')) return 'application/rtf';
  if (lower.endsWith('.txt') ||
      lower.endsWith('.log') ||
      lower.endsWith('.csv') ||
      lower.endsWith('.json') ||
      lower.endsWith('.xml') ||
      lower.endsWith('.md') ||
      lower.endsWith('.yaml') ||
      lower.endsWith('.yml')) {
    return 'text/plain';
  }
  if (lower.endsWith('.mp3')) return 'audio/mpeg';
  if (lower.endsWith('.wav')) return 'audio/wav';
  if (lower.endsWith('.ogg')) return 'audio/ogg';
  if (lower.endsWith('.m4a')) return 'audio/mp4';
  if (lower.endsWith('.mp4')) return 'video/mp4';
  if (lower.endsWith('.webm')) return 'video/webm';
  return 'application/octet-stream';
}

enum AttachmentContextAction { saveAs, copy, share }

bool get usesAttachmentContextMenu =>
    defaultTargetPlatform == TargetPlatform.windows ||
    defaultTargetPlatform == TargetPlatform.linux ||
    defaultTargetPlatform == TargetPlatform.android;

bool get supportsAttachmentSharing =>
    defaultTargetPlatform == TargetPlatform.android;

bool attachmentIsCopyableText(String fileName) {
  final lower = fileName.toLowerCase();
  return attachmentMimeType(fileName).startsWith('text/') ||
      const <String>[
        '.cfg',
        '.conf',
        '.css',
        '.dart',
        '.htm',
        '.html',
        '.ini',
        '.js',
        '.properties',
        '.ps1',
        '.py',
        '.sh',
        '.sql',
        '.toml',
        '.ts',
      ].any(lower.endsWith);
}

bool attachmentIsCopyableImage(String fileName) {
  final lower = fileName.toLowerCase();
  return const <String>[
    '.bmp',
    '.gif',
    '.ico',
    '.jpeg',
    '.jpg',
    '.png',
    '.tif',
    '.tiff',
    '.webp',
  ].any(lower.endsWith);
}

bool attachmentIsPdf(String fileName) =>
    fileName.toLowerCase().endsWith('.pdf');

class InlinePdfAttachmentPreview extends StatefulWidget {
  const InlinePdfAttachmentPreview({required this.bytes, super.key});

  final Uint8List bytes;

  /// Height of the preview box; every page is fitted whole into it, so a
  /// wide card dialog no longer enlarges the page past the box and the page
  /// fits the dialog without scrolling it (owner report, 01.11.2026).
  static double boxHeightFor(BuildContext context) =>
      (MediaQuery.sizeOf(context).height * 0.45).clamp(280.0, 560.0);

  @override
  State<InlinePdfAttachmentPreview> createState() =>
      _InlinePdfAttachmentPreviewState();
}

/// Opens the document once, renders the pages one after another into images
/// sized to the box and closes it. pdfrx's own page widgets re-requested and
/// cancelled renders on every rebuild of the card dialog and could leave the
/// preview blank or loading for good.
class _InlinePdfAttachmentPreviewState
    extends State<InlinePdfAttachmentPreview> {
  final scrollController = ScrollController();
  List<double> pageAspects = const [];
  final pageImages = <int, ui.Image>{};
  bool failed = false;
  int generation = 0;
  double? pixelHeight;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final scale = MediaQuery.devicePixelRatioOf(context).clamp(1.0, 3.0);
    final height = (InlinePdfAttachmentPreview.boxHeightFor(context) * scale)
        .roundToDouble();
    if (pixelHeight != height) {
      pixelHeight = height;
      renderDocument();
    }
  }

  @override
  void didUpdateWidget(covariant InlinePdfAttachmentPreview oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.bytes, widget.bytes) &&
        !listEquals(oldWidget.bytes, widget.bytes)) {
      renderDocument();
    }
  }

  void clearImages() {
    for (final image in pageImages.values) {
      image.dispose();
    }
    pageImages.clear();
  }

  Future<void> renderDocument() async {
    final run = ++generation;
    clearImages();
    pageAspects = const [];
    failed = false;
    final pixelHeight = this.pixelHeight!;
    PdfDocument? document;
    try {
      // openData streams files over 1 MB to PDFium through callbacks into
      // this isolate, which now and then deadlocked on a later opening (the
      // preview kept loading). The whole attachment is in memory anyway.
      final data = widget.bytes;
      document = await PdfDocument.openCustom(
        read: (buffer, position, size) {
          final count = min(size, data.length - position);
          if (count < 0) return -1;
          buffer.setRange(0, count, data, position);
          return count;
        },
        fileSize: data.length,
        maxSizeToCacheOnMemory: data.length,
        sourceName: 'attachment-$run-${identityHashCode(this)}',
      );
      if (!mounted || run != generation) return;
      setState(() {
        pageAspects = [
          for (final page in document!.pages) page.width / page.height,
        ];
      });
      for (var index = 0; index < document.pages.length; index++) {
        final page = document.pages[index];
        final rendered = await page.render(
          fullWidth: pixelHeight * page.width / page.height,
          fullHeight: pixelHeight,
          backgroundColor: 0xffffffff,
        );
        if (rendered == null) continue;
        try {
          final image = await rendered.createImage();
          if (!mounted || run != generation) {
            image.dispose();
            return;
          }
          setState(() => pageImages[index] = image);
        } finally {
          rendered.dispose();
        }
      }
    } catch (_) {
      if (mounted && run == generation) setState(() => failed = true);
    } finally {
      await document?.dispose();
    }
  }

  @override
  void dispose() {
    generation++;
    clearImages();
    scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final boxHeight = InlinePdfAttachmentPreview.boxHeightFor(context);
    Widget content;
    if (failed) {
      content = const Center(
        child: Text(
            'Не удалось показать PDF. Нажмите, чтобы открыть в программе.'),
      );
    } else if (pageAspects.isEmpty) {
      content = const Center(child: CircularProgressIndicator());
    } else {
      content = Scrollbar(
        controller: scrollController,
        thumbVisibility: true,
        child: ListView.builder(
          controller: scrollController,
          primary: false,
          itemCount: pageAspects.length,
          itemBuilder: (context, index) {
            final image = pageImages[index];
            return Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: SizedBox(
                height: boxHeight,
                child: Center(
                  child: AspectRatio(
                    aspectRatio: pageAspects[index],
                    child: ColoredBox(
                      color: Colors.white,
                      child: image == null
                          ? null
                          : RawImage(
                              key: ValueKey('inlinePdfPage-$index'),
                              image: image,
                              fit: BoxFit.contain,
                              filterQuality: FilterQuality.medium,
                            ),
                    ),
                  ),
                ),
              ),
            );
          },
        ),
      );
    }
    return SizedBox(
      height: boxHeight,
      width: double.infinity,
      child: content,
    );
  }
}

bool attachmentCanBeCopied(String fileName) =>
    attachmentIsCopyableText(fileName) || attachmentIsCopyableImage(fileName);

bool attachmentHasInlinePreview(String fileName) =>
    attachmentIsCopyableText(fileName) ||
    attachmentIsCopyableImage(fileName) ||
    attachmentIsPdf(fileName);

Widget selectableTextAttachmentPreview(
  String fileName,
  Uint8List bytes, {
  required Key key,
}) {
  try {
    final text = decodeTextAttachment(bytes);
    return Container(
      key: key,
      width: double.infinity,
      constraints: const BoxConstraints(maxHeight: 320),
      padding: const EdgeInsets.all(8),
      color: const Color(0x14000000),
      child: SingleChildScrollView(
        primary: false,
        child: SelectableText(
          text,
          style: const TextStyle(
            fontFamily: 'monospace',
            fontSize: 14,
            height: 1.35,
          ),
        ),
      ),
    );
  } on FormatException catch (error) {
    return Padding(
      key: key,
      padding: const EdgeInsets.all(8),
      child: Text(
        'Не удалось показать текст $fileName: ${error.message}',
        style: const TextStyle(color: Colors.redAccent),
      ),
    );
  }
}

SecretAttachment? attachmentAtGlobalPosition(
  BuildContext context,
  Offset globalPosition,
  List<SecretAttachment> attachments,
  List<String> keyPrefixes,
) {
  if (context is! Element) return null;
  SecretAttachment? result;
  void visit(Element element) {
    if (result != null) return;
    final key = element.widget.key;
    if (key is ValueKey<String>) {
      for (final attachment in attachments) {
        if (keyPrefixes.any(
          (prefix) => key.value == '$prefix${attachment.fileName}',
        )) {
          final renderObject = element.renderObject;
          if (renderObject is RenderBox && renderObject.hasSize) {
            final bounds = Rect.fromPoints(
                renderObject.localToGlobal(Offset.zero),
                renderObject
                    .localToGlobal(renderObject.size.bottomRight(Offset.zero)));
            if (bounds.contains(globalPosition)) {
              result = attachment;
              return;
            }
          }
        }
      }
    }
    element.visitChildren(visit);
  }

  context.visitChildren(visit);
  return result;
}

bool globalPositionIsInsideKey(
  BuildContext context,
  Offset globalPosition,
  Key targetKey,
) {
  if (context is! Element) return false;
  var inside = false;
  void visit(Element element) {
    if (inside) return;
    if (element.widget.key == targetKey) {
      final renderObject = element.renderObject;
      if (renderObject is RenderBox && renderObject.hasSize) {
        final bounds = Rect.fromPoints(
            renderObject.localToGlobal(Offset.zero),
            renderObject
                .localToGlobal(renderObject.size.bottomRight(Offset.zero)));
        inside = bounds.contains(globalPosition);
      }
    }
    if (!inside) element.visitChildren(visit);
  }

  context.visitChildren(visit);
  return inside;
}

bool bytesContainAsciiAt(Uint8List bytes, int offset, String signature) {
  if (bytes.length < offset + signature.length) return false;
  for (var index = 0; index < signature.length; index++) {
    if (bytes[offset + index] != signature.codeUnitAt(index)) return false;
  }
  return true;
}

String imageFileExtension(Uint8List bytes) {
  if (bytes.length >= 4 &&
      bytes[0] == 0x89 &&
      bytes[1] == 0x50 &&
      bytes[2] == 0x4e &&
      bytes[3] == 0x47) {
    return '.png';
  }
  if (bytes.length >= 3 &&
      bytes[0] == 0xff &&
      bytes[1] == 0xd8 &&
      bytes[2] == 0xff) {
    return '.jpg';
  }
  if (bytesContainAsciiAt(bytes, 0, 'GIF87a') ||
      bytesContainAsciiAt(bytes, 0, 'GIF89a')) {
    return '.gif';
  }
  if (bytes.length >= 2 && bytes[0] == 0x42 && bytes[1] == 0x4d) {
    return '.bmp';
  }
  if (bytesContainAsciiAt(bytes, 0, 'RIFF') &&
      bytesContainAsciiAt(bytes, 8, 'WEBP')) {
    return '.webp';
  }
  return '.png';
}

String cardBackgroundImageFileName(String title, Uint8List bytes) {
  final baseName = safeFileComponent(title.trim());
  return '${baseName.isEmpty ? 'card-image' : baseName}'
      '${imageFileExtension(bytes)}';
}

String decodeTextAttachment(Uint8List bytes) {
  if (bytes.length >= 2 && bytes[0] == 0xff && bytes[1] == 0xfe) {
    if (bytes.length.isOdd) {
      throw const FormatException('Повреждённый текст UTF-16.');
    }
    return String.fromCharCodes([
      for (var index = 2; index < bytes.length; index += 2)
        bytes[index] | (bytes[index + 1] << 8),
    ]);
  }
  if (bytes.length >= 2 && bytes[0] == 0xfe && bytes[1] == 0xff) {
    if (bytes.length.isOdd) {
      throw const FormatException('Повреждённый текст UTF-16.');
    }
    return String.fromCharCodes([
      for (var index = 2; index < bytes.length; index += 2)
        (bytes[index] << 8) | bytes[index + 1],
    ]);
  }
  final offset = bytes.length >= 3 &&
          bytes[0] == 0xef &&
          bytes[1] == 0xbb &&
          bytes[2] == 0xbf
      ? 3
      : 0;
  return utf8.decode(bytes.sublist(offset), allowMalformed: false);
}

Future<void> copyAttachmentBytesToClipboard(
  String fileName,
  Uint8List bytes,
) async {
  if (attachmentIsCopyableText(fileName)) {
    await copySensitiveText(decodeTextAttachment(bytes));
    return;
  }
  if (attachmentIsCopyableImage(fileName)) {
    final decoded = image.decodeImage(bytes);
    if (decoded == null) {
      throw const FormatException('Не удалось распознать изображение.');
    }
    final clipboardBytes = Uint8List.fromList(
      Platform.isWindows
          ? image.encodeBmp(
              decoded.convert(
                format: image.Format.uint8,
                numChannels: 4,
              ),
            )
          : image.encodePng(decoded),
    );
    await windowChannel.invokeMethod<void>(
      'writeClipboardImage',
      clipboardBytes,
    );
    return;
  }
  throw const FormatException('Этот тип вложения нельзя скопировать.');
}

Future<void> shareAttachmentBytesWithSystem(
  String fileName,
  Uint8List bytes,
) async {
  final directory = await getTemporaryDirectory();
  final safeName = fileName
      .replaceAll(RegExp(r'[\\/:*?<>|]'), '_')
      .replaceAll(String.fromCharCode(34), '_')
      .trim();
  final shareDirectory = Directory(
    '${directory.path}${Platform.pathSeparator}'
    'wallet_aps_share_${DateTime.now().microsecondsSinceEpoch}',
  );
  await shareDirectory.create(recursive: true);
  final file = File(
    '${shareDirectory.path}${Platform.pathSeparator}'
    '${safeName.isEmpty ? 'attachment' : safeName}',
  );
  await file.writeAsBytes(bytes, flush: true);
  final shared = await spbWalletChannel.invokeMethod<bool>('shareFile', {
    'path': file.path,
    'mimeType': attachmentMimeType(fileName),
  });
  if (shared != true) {
    throw StateError('Android не смог передать файл другому приложению.');
  }
}

Future<AttachmentContextAction?> showAttachmentContextMenu(
  BuildContext context,
  Offset globalPosition, {
  required bool allowCopy,
  bool allowShare = false,
}) {
  final overlay = Overlay.of(context).context.findRenderObject() as RenderBox;
  return showSkinMenu<AttachmentContextAction>(
    context: context,
    position: RelativeRect.fromRect(
      overlay.globalToLocal(globalPosition) & const Size(1, 1),
      Offset.zero & overlay.size,
    ),
    items: [
      const PopupMenuItem<AttachmentContextAction>(
        key: Key('attachmentSaveAsMenuItem'),
        value: AttachmentContextAction.saveAs,
        child: ContextMenuLabel('Сохранить как', icon: Icons.save_alt),
      ),
      if (allowCopy)
        const PopupMenuItem<AttachmentContextAction>(
          key: Key('attachmentCopyMenuItem'),
          value: AttachmentContextAction.copy,
          child: ContextMenuLabel('Копировать', icon: Icons.content_copy),
        ),
      if (allowShare)
        const PopupMenuItem<AttachmentContextAction>(
          key: Key('attachmentShareMenuItem'),
          value: AttachmentContextAction.share,
          child: ContextMenuLabel('Поделиться', icon: Icons.share_outlined),
        ),
    ],
  );
}

({String fileName, Uint8List bytes}) gallerySafeAttachmentExport(
  String originalFileName,
  Uint8List bytes, {
  bool? isAndroid,
}) {
  final lowerName = originalFileName.toLowerCase();
  final isGalleryImage = const <String>[
    '.png',
    '.jpg',
    '.jpeg',
    '.gif',
    '.webp',
    '.bmp',
    '.heic',
    '.heif',
    '.tif',
    '.tiff',
    '.avif',
    '.dng',
    '.svg',
  ].any(lowerName.endsWith);
  if (!(isAndroid ?? Platform.isAndroid) || !isGalleryImage) {
    return (fileName: originalFileName, bytes: bytes);
  }
  final safeOriginal = originalFileName
      .replaceAll(RegExp(r'[\\/:*?<>|]'), '_')
      .replaceAll(String.fromCharCode(34), '_')
      .trim();
  final archiveName = safeOriginal.isEmpty ? 'attachment' : safeOriginal;
  final baseName = archiveName.replaceFirst(RegExp(r'\.[^.]+$'), '');
  final archive = Archive()..addFile(ArchiveFile.bytes(archiveName, bytes));
  return (
    fileName: '${baseName.isEmpty ? 'attachment' : baseName}.apsattachment.zip',
    bytes: Uint8List.fromList(ZipEncoder().encode(archive)),
  );
}

/// Writes the working copy that an external program opens.
///
/// A viewer that still holds the previous copy (Foxit, Word) keeps the file
/// locked. The same contents are then opened again as they are, and new
/// contents go into a fresh folder under the same file name.
Future<File> writeAttachmentWorkingCopy(
  Directory directory,
  String fileName,
  Uint8List bytes,
) async {
  final file = File('${directory.path}${Platform.pathSeparator}$fileName');
  try {
    await file.writeAsBytes(bytes, flush: true);
    return file;
  } on FileSystemException {
    try {
      if (listEquals(await file.readAsBytes(), bytes)) return file;
    } on FileSystemException {
      // The viewer does not allow reading either; a fresh copy follows.
    }
  }
  final fresh = Directory(
    '${directory.path}${Platform.pathSeparator}'
    'wallet_aps_open_${DateTime.now().microsecondsSinceEpoch}',
  );
  await fresh.create(recursive: true);
  final copy = File('${fresh.path}${Platform.pathSeparator}$fileName');
  await copy.writeAsBytes(bytes, flush: true);
  return copy;
}

Future<void> openAttachmentBytesWithSystem(
  String fileName,
  Uint8List bytes,
) async {
  final directory = await getTemporaryDirectory();
  final safeName = fileName
      .replaceAll(RegExp(r'[\\/:*?<>|]'), '_')
      .replaceAll(String.fromCharCode(34), '_');
  // FileProvider supplies the real MIME type. The service extension prevents
  // gallery applications from treating the private working copy as a photo.
  final temporaryName = Platform.isAndroid
      ? 'wallet_aps_${safeName.hashCode.toUnsigned(32)}.apsblob'
      : 'wallet_aps_$safeName';
  final file =
      await writeAttachmentWorkingCopy(directory, temporaryName, bytes);
  if (Platform.isAndroid || Platform.isIOS || Platform.isMacOS) {
    final opened = await spbWalletChannel.invokeMethod<bool>('openFile', {
      'path': file.path,
      'mimeType': attachmentMimeType(fileName),
    });
    if (opened != true) {
      throw StateError('Android не смог открыть файл системным приложением.');
    }
    return;
  }
  if (Platform.isWindows) {
    await Process.start(
        'cmd',
        [
          '/c',
          'start',
          '',
          file.path,
        ],
        runInShell: true);
  } else if (Platform.isMacOS) {
    await Process.start('open', [file.path]);
  } else {
    await Process.start('xdg-open', [file.path]);
  }
}

String defaultIconForTemplateName(String name, Iterable<String> fieldLabels) {
  final text = ([name, ...fieldLabels]).join(' ').toLowerCase();
  if (text.contains('банк') ||
      text.contains('bank') ||
      text.contains('счет') ||
      text.contains('account')) {
    return 'bank';
  }
  if (text.contains('карта') || text.contains('card') || text.contains('cvv')) {
    return 'card';
  }
  if (text.contains('wi-fi') ||
      text.contains('wifi') ||
      text.contains('ssid')) {
    return 'wifi';
  }
  if (text.contains('почт') ||
      text.contains('mail') ||
      text.contains('email')) {
    return 'mail';
  }
  if (text.contains('паспорт') ||
      text.contains('документ') ||
      text.contains('удостовер') ||
      text.contains('document') ||
      text.contains('identity')) {
    return 'id';
  }
  if (text.contains('сервер') ||
      text.contains('server') ||
      text.contains('ssh') ||
      text.contains('host')) {
    return 'server';
  }
  if (text.contains('лиценз') ||
      text.contains('license') ||
      text.contains('ключ продукта')) {
    return 'license';
  }
  if (text.contains('замет') ||
      text.contains('note') ||
      text.contains('memo')) {
    return 'note';
  }
  if (text.contains('телефон') || text.contains('phone')) return 'phone';
  if (text.contains('сайт') ||
      text.contains('url') ||
      text.contains('web') ||
      text.contains('internet')) {
    return 'globe';
  }
  if (text.contains('облак') || text.contains('cloud')) return 'cloud';
  if (text.contains('база') || text.contains('database')) return 'database';
  if (text.contains('крипт') ||
      text.contains('bitcoin') ||
      text.contains('crypto')) {
    return 'crypto';
  }
  if (text.contains('pin') ||
      text.contains('парол') ||
      text.contains('password') ||
      text.contains('логин')) {
    return 'key';
  }
  return 'key';
}

String itemIconId(SecretItem item, CardTemplate template) {
  final iconId = item.iconId;
  return iconId == null || iconId.isEmpty ? template.iconId : iconId;
}

String syntheticSpbIconIdForUi(String uiIconId) {
  // A legacy icon selected from an existing .swl must retain its real ID.
  // Hashing it would make the old database point at a different icon.
  if (RegExp(r'^[0-9A-Fa-f]{16}$').hasMatch(uiIconId)) {
    return uiIconId.toUpperCase();
  }
  var first = 2166136261;
  var second = 2166136261 ^ 0x9e3779b9;
  for (final codeUnit in 'wallet-aps-icon:$uiIconId'.codeUnits) {
    first ^= codeUnit;
    first = (first * 16777619) & 0xffffffff;
    second ^= codeUnit + 31;
    second = (second * 16777619) & 0xffffffff;
  }
  return first.toRadixString(16).padLeft(8, '0').toUpperCase() +
      second.toRadixString(16).padLeft(8, '0').toUpperCase();
}

String? uiIconIdFromSyntheticSpbIcon(String spbIconId) {
  final normalized = spbIconId.toUpperCase();
  for (final icon in templateIcons) {
    if (syntheticSpbIconIdForUi(icon.id) == normalized) return icon.id;
  }
  for (final asset in spb64PngIconAssets) {
    if (syntheticSpbIconIdForUi(asset) == normalized) return asset;
    final relative = asset.startsWith('spb://') ? asset.substring(6) : asset;
    // Releases up to v0.1.18 hashed the loose-file asset path. Recognize
    // those IDs after moving the images into the single packed asset.
    if (syntheticSpbIconIdForUi('assets/spb_icons_package/$relative') ==
            normalized ||
        syntheticSpbIconIdForUi(
              'assets/spb_wallet_libraries/icons/$relative',
            ) ==
            normalized) {
      return asset;
    }
  }
  return null;
}

const _spbOriginalIconAssetDirectory = 'spb://apk_icons/res/drawable-hdpi';

// Built-in Spb Wallet IconID values are stable identifiers, not row numbers.
// Keep the correspondence explicit: database order differs from icons_NNN.png.
const spbOriginalIconAssets = <String, String>{
  // Finance.
  'A74FE6691728757D': '$_spbOriginalIconAssetDirectory/icons_010.png', // Visa
  'E4186A7B247E2B1D': '$_spbOriginalIconAssetDirectory/icons_068.png', // Bank
  '4428DBE8E0FDBEF5':
      '$_spbOriginalIconAssetDirectory/icons_011.png', // MasterCard
  'BD097D2EE2FA614A': '$_spbOriginalIconAssetDirectory/icons_012.png', // Cirrus
  '6FCAF114B73422CF':
      '$_spbOriginalIconAssetDirectory/icons_013.png', // Diners Club
  '490FA51A66910C69':
      '$_spbOriginalIconAssetDirectory/icons_014.png', // American Express
  '556D5E8F02589023':
      '$_spbOriginalIconAssetDirectory/icons_025.png', // Traveller cheque
  '7291F51A432B6530':
      '$_spbOriginalIconAssetDirectory/icons_052.png', // Loan / mortgage
  '40F61F0CE55A0757':
      '$_spbOriginalIconAssetDirectory/icons_053.png', // Investments
  'D3AB05E94F9E4C18':
      '$_spbOriginalIconAssetDirectory/icons_026.png', // Calling card
  '52AB4DC040DF39EA':
      '$_spbOriginalIconAssetDirectory/icons_027.png', // Personal insurance
  'AD817751F169F5F9':
      '$_spbOriginalIconAssetDirectory/icons_024.png', // Insurance policy
  'CEBAB052995FF2BA':
      '$_spbOriginalIconAssetDirectory/icons_017.png', // Generic card
  '71076D75AD9AD080':
      '$_spbOriginalIconAssetDirectory/icons_015.png', // Discover
  '26DAEC5D7E4E6715':
      '$_spbOriginalIconAssetDirectory/icons_016.png', // Maestro
  // Personal records.
  '289B3CF7980A951E':
      '$_spbOriginalIconAssetDirectory/icons_041.png', // Automobile
  '20678C366BED420F':
      '$_spbOriginalIconAssetDirectory/icons_055.png', // Clothing sizes
  'E8950204C5B13337':
      '$_spbOriginalIconAssetDirectory/icons_051.png', // Glasses
  '9DEB9BC675EC569A':
      '$_spbOriginalIconAssetDirectory/icons_033.png', // Voter card
  'AC2FDDB9D988A96E':
      '$_spbOriginalIconAssetDirectory/icons_018.png', // Driver license
  'F7F133A9EDA8AD3E':
      '$_spbOriginalIconAssetDirectory/icons_019.png', // Passport
  '364C9DE41B5927E4':
      '$_spbOriginalIconAssetDirectory/icons_035.png', // Personal card
  'C0F3D5137928104F':
      '$_spbOriginalIconAssetDirectory/icons_020.png', // Social security
  'D8466DC42C598628':
      '$_spbOriginalIconAssetDirectory/icons_036.png', // Library card
  'F1DF61C4072919F4':
      '$_spbOriginalIconAssetDirectory/icons_037.png', // Membership
  '55B25AA977BBABA0':
      '$_spbOriginalIconAssetDirectory/icons_056.png', // Prescription
  '5DB82F9F9859FF2C':
      '$_spbOriginalIconAssetDirectory/icons_058.png', // Meal delivery
  '7650B2DDF2971084':
      '$_spbOriginalIconAssetDirectory/icons_057.png', // Restaurant
  'D0A03FA49259E894':
      '$_spbOriginalIconAssetDirectory/icons_065.png', // Combination lock
  '6ACC0F32AAB28ED8': '$_spbOriginalIconAssetDirectory/icons_050.png', // Event
  'CAACFBE92AAC7C7D':
      '$_spbOriginalIconAssetDirectory/icons_028.png', // Frequent flyer
  'AB540457E8E62887':
      '$_spbOriginalIconAssetDirectory/icons_029.png', // Garage door
  'E610927897C0F039': '$_spbOriginalIconAssetDirectory/icons_060.png', // Pet
  'EDE2A1A2E3B172D5':
      '$_spbOriginalIconAssetDirectory/icons_066.png', // Warranty
  '38A06822A088D80F':
      '$_spbOriginalIconAssetDirectory/icons_067.png', // Training
  'BC8395AF3885E099':
      '$_spbOriginalIconAssetDirectory/icons_030.png', // Password history
  '28A67DABE33DA42B':
      '$_spbOriginalIconAssetDirectory/icons_046.png', // Mobile phone
  // Contacts, Internet and computers.
  '14BD44DE9F2F4F99':
      '$_spbOriginalIconAssetDirectory/icons_034.png', // Contact
  'B8058FF4BA946340':
      '$_spbOriginalIconAssetDirectory/icons_045.png', // Home service
  'E5442EED85AD0572':
      '$_spbOriginalIconAssetDirectory/icons_063.png', // Emergency
  '62767D3E1BC8E2C8':
      '$_spbOriginalIconAssetDirectory/icons_061.png', // Note / file
  '867CA874B9508C95': '$_spbOriginalIconAssetDirectory/icons_021.png', // Email
  'A6E0F0CFDFAF6928':
      '$_spbOriginalIconAssetDirectory/icons_022.png', // Website
  '087CF65FC366A122':
      '$_spbOriginalIconAssetDirectory/icons_038.png', // Serial number
  'B7D8EDDF4E4F493E':
      '$_spbOriginalIconAssetDirectory/icons_023.png', // Software serial
  '27445EACFC5DD8D9':
      '$_spbOriginalIconAssetDirectory/icons_062.png', // Voice mail
  '31785C316B046C3F':
      '$_spbOriginalIconAssetDirectory/icons_039.png', // Internet settings
  '24760DEDF9C71546':
      '$_spbOriginalIconAssetDirectory/icons_047.png', // Network
  '508A24D5C6B90C54': '$_spbOriginalIconAssetDirectory/icons_031.png', // Server
  'BC51FC021F344286':
      '$_spbOriginalIconAssetDirectory/icons_040.png', // Hosting
  '243B78A1D8C7E32C':
      '$_spbOriginalIconAssetDirectory/icons_032.png', // Online shopping
  // Travel.
  '97973FA7389FFE1C':
      '$_spbOriginalIconAssetDirectory/icons_054.png', // Car rental
  '68E51FEE9B8D4E7C': '$_spbOriginalIconAssetDirectory/icons_044.png', // Flight
  '06D4F7F69F1E42E5': '$_spbOriginalIconAssetDirectory/icons_049.png', // Hotel
  'DAECE1D88696E125':
      '$_spbOriginalIconAssetDirectory/icons_064.png', // Ground transport
  '5DEF85654F9DC2CD': '$_spbOriginalIconAssetDirectory/icons_042.png', // ISIC
  'A06AD15403B46BAB': '$_spbOriginalIconAssetDirectory/icons_043.png', // ITIC
  '30E614ECB34BA668':
      '$_spbOriginalIconAssetDirectory/icons_048.png', // Travel visa
  // Default folders.
  '54320B4412A08007':
      '$_spbOriginalIconAssetDirectory/icons_003.png', // Credit cards
  'E864A803F91DA5C4':
      '$_spbOriginalIconAssetDirectory/icons_005.png', // Finance
  '4863F2D4E9D399F6':
      '$_spbOriginalIconAssetDirectory/icons_006.png', // Personal
  '96DAFC9A4C1F55F6': '$_spbOriginalIconAssetDirectory/icons_004.png', // Family
  '5D595FE47887E6C9': '$_spbOriginalIconAssetDirectory/icons_008.png', // Work
  '6E4AAD6B4F39E378':
      '$_spbOriginalIconAssetDirectory/icons_002.png', // Computers
  '0C1E037B56E9E59B':
      '$_spbOriginalIconAssetDirectory/icons_001.png', // Leisure
};

const spbDefaultOriginalIconAsset =
    '$_spbOriginalIconAssetDirectory/icons_001.png';
const spbPasswordTemplateIconAsset =
    '$_spbOriginalIconAssetDirectory/icons_030.png';

const spbFolderIconAssetsById = <String, String>{
  '54320B4412A08007': '$_spbOriginalIconAssetDirectory/icons_003.png',
  'E864A803F91DA5C4': '$_spbOriginalIconAssetDirectory/icons_005.png',
  '4863F2D4E9D399F6': '$_spbOriginalIconAssetDirectory/icons_006.png',
  '96DAFC9A4C1F55F6': '$_spbOriginalIconAssetDirectory/icons_004.png',
  '5D595FE47887E6C9': '$_spbOriginalIconAssetDirectory/icons_008.png',
  '6E4AAD6B4F39E378': '$_spbOriginalIconAssetDirectory/icons_002.png',
  '0C1E037B56E9E59B': '$_spbOriginalIconAssetDirectory/icons_001.png',
};

const spbFolderIconAssetsByName = <String, String>{
  'air': '$_spbOriginalIconAssetDirectory/icons_007.png',
  'auto': '$_spbOriginalIconAssetDirectory/icons_009.png',
  'bank': '$_spbOriginalIconAssetDirectory/icons_005.png',
  'business': '$_spbOriginalIconAssetDirectory/icons_008.png',
  'internet': '$_spbOriginalIconAssetDirectory/icons_002.png',
};

String spbFolderIconAsset(String path, String iconId) {
  final normalizedIconId = iconId.toUpperCase();
  if (spbEmbeddedIconPngs.containsKey(normalizedIconId)) {
    return normalizedIconId;
  }
  final selectedUiIcon = uiIconIdFromSyntheticSpbIcon(normalizedIconId);
  if (selectedUiIcon != null) return selectedUiIcon;
  final storedFolderIcon = spbFolderIconAssetsById[normalizedIconId];
  if (storedFolderIcon != null) return storedFolderIcon;
  final originalIcon = spbOriginalIconAsset(normalizedIconId);
  if (originalIcon != null) return originalIcon;
  final name = path.split(RegExp(r'\s*/\s*')).last.trim().toLowerCase();
  return spbFolderIconAssetsByName[name] ?? spbDefaultOriginalIconAsset;
}

String formatCardModifiedAt(DateTime value) {
  final local = value.toLocal();
  String twoDigits(int number) => number.toString().padLeft(2, '0');
  return '${twoDigits(local.day)}.${twoDigits(local.month)}.${local.year} '
      '${twoDigits(local.hour)}:${twoDigits(local.minute)}';
}

String spbTemplateIconForUi(SpbWalletTemplateRecord template) {
  final iconId = template.iconId.toUpperCase();
  if (spbEmbeddedIconPngs.containsKey(iconId)) return iconId;
  final normalizedName = template.name.toLowerCase();
  if (iconId == '62767D3E1BC8E2C8' &&
      (normalizedName.contains('парол') ||
          normalizedName.contains('password'))) {
    return spbPasswordTemplateIconAsset;
  }
  if (spbOriginalIconAsset(iconId) != null) return iconId;
  final selectedUiIcon = uiIconIdFromSyntheticSpbIcon(iconId);
  if (selectedUiIcon != null) return selectedUiIcon;
  return defaultIconForTemplateName(
    template.name,
    template.fields.map((field) => field.name),
  );
}

String? spbOriginalIconAsset(String iconId) {
  return spbOriginalIconAssets[iconId.toUpperCase()];
}

String? spbPngIconAsset(String iconId) {
  if ((iconId.startsWith('spb://') ||
          iconId.startsWith('assets/spb_icons_package/') ||
          iconId.startsWith('assets/spb_wallet_libraries/icons/')) &&
      iconId.toLowerCase().endsWith('.png')) {
    return normalizeSpbPackedIconId(iconId);
  }
  return spbOriginalIconAsset(iconId);
}

bool spbIconCanRender(String iconId) =>
    spbEmbeddedIconPngs.containsKey(iconId.toUpperCase()) ||
    spbPngIconAsset(iconId) != null;

String spbCardIconForUi(String cardIconId, String templateIconId) {
  if (cardIconId.isEmpty) return templateIconId;
  final normalized = cardIconId.toUpperCase();
  if (spbIconCanRender(normalized)) return normalized;
  return uiIconIdFromSyntheticSpbIcon(cardIconId) ?? templateIconId;
}

String makeId(String prefix) {
  final random = Random.secure();
  final suffix = List.generate(
    12,
    (_) => random.nextInt(16).toRadixString(16),
  ).join();
  return '${prefix}_$suffix';
}

enum EntryMode { openSwl, createSwl }

enum VirtualKeyboardMode { numeric, uppercase, lowercase, symbols }

const spbDescriptionFieldId = '__spb_description';
const spbWalletChannel = MethodChannel('wallet_aps/spb_wallet');
const windowChannel = MethodChannel('wallet_aps/window');
const androidAttachmentDropChannel = MethodChannel(
  'wallet_aps/android_attachment_drop',
);

bool isNotesLabel(String label) {
  final normalized = label.trim().toLowerCase();
  return normalized == 'note' ||
      normalized == 'notes' ||
      normalized == 'заметка' ||
      normalized == 'заметки' ||
      normalized.contains('замет');
}

bool isRealNotesField(FieldDefinition field) {
  if (field.id == spbDescriptionFieldId) return false;
  final normalizedId = field.id.trim().toLowerCase();
  return normalizedId == 'note' ||
      normalizedId == 'notes' ||
      isNotesLabel(field.label);
}

bool fieldTypeIsSecret(String type) =>
    type == 'password' || type == 'custom_secret';

bool fieldDefinitionIsSecret(FieldDefinition field) =>
    field.secret || fieldTypeIsSecret(field.type);

bool spbFieldIsSecret(int fieldTypeId, String fieldName) {
  if (fieldTypeId == 4) return true;
  final normalized = fieldName.toLowerCase();
  return normalized.contains('password') ||
      normalized.contains('pass') ||
      normalized.contains('парол') ||
      normalized.contains('pin') ||
      normalized.contains('пин') ||
      normalized.contains('cvv') ||
      normalized.contains('код');
}

String secretFieldTypeForName(String fieldName) {
  final normalized = fieldName.trim().toLowerCase();
  if (normalized.contains('парол') ||
      normalized.contains('password') ||
      normalized.contains('pass')) {
    return 'password';
  }
  return 'custom_secret';
}

String spbFieldTypeToUi(int fieldTypeId, [String fieldName = '']) {
  if (spbFieldIsSecret(fieldTypeId, fieldName)) {
    return secretFieldTypeForName(fieldName);
  }
  switch (fieldTypeId) {
    case 2:
      return 'number';
    case 6:
      return 'url';
    case 7:
      return 'email';
    case 8:
      return 'phone';
    default:
      return 'text';
  }
}

String fieldDisplayValue(
  FieldDefinition field,
  String value, {
  required bool revealed,
}) =>
    fieldDefinitionIsSecret(field) && !revealed ? '••••••••' : value;

String noteFieldIdForTemplate(CardTemplate template) {
  for (final field in template.fields) {
    if (field.id == spbDescriptionFieldId) return spbDescriptionFieldId;
  }
  for (final field in template.fields) {
    if (isRealNotesField(field)) return field.id;
  }
  return spbDescriptionFieldId;
}

Map<String, String> spbCardValuesForUi(
  CardTemplate template,
  SpbWalletCardRecord card,
) {
  final values = Map<String, String>.from(card.fieldValues);
  values.remove(spbDescriptionFieldId);
  values.removeWhere((_, value) => !cardFieldValueIsPopulated(value));
  if (card.description.trim().isNotEmpty) {
    values[spbDescriptionFieldId] = card.description;
  }
  return values;
}

bool cardFieldValueIsPopulated(String value) {
  final normalized = value.trim().toLowerCase();
  return normalized.isNotEmpty && normalized != 'http://www';
}

List<FieldDefinition> fieldsForItem(
  CardTemplate template,
  SecretItem item, {
  bool includeHidden = false,
}) {
  final byId = <String, FieldDefinition>{
    for (final field in template.fields) field.id: field,
    for (final field in item.customFields) field.id: field,
  };
  final populatedValueIds = item.values.entries
      .where((entry) => cardFieldValueIsPopulated(entry.value))
      .map((entry) => entry.key);
  for (final id in populatedValueIds) {
    byId.putIfAbsent(
      id,
      () => FieldDefinition(
        id: id,
        label: 'Сохранённое поле ${id.length > 8 ? id.substring(0, 8) : id}',
        type: 'text',
      ),
    );
  }
  final visibleIds = projectVisibleFieldIds(
    definedIds: byId.keys,
    valueIds: populatedValueIds,
    preferredOrder: item.fieldOrder,
    hiddenIds: includeHidden ? const {} : item.hiddenFieldIds,
  );
  return [for (final id in visibleIds) byId[id]!];
}

int spbFieldTypeId(FieldDefinition field) {
  if (fieldTypeIsSecret(field.type)) {
    return 4;
  }
  switch (field.type) {
    case 'multiline_note':
      return 1;
    case 'url':
      return 6;
    case 'email':
      return 7;
    case 'date':
      return 1;
    case 'phone':
      return 8;
    case 'number':
      return 2;
    default:
      return 1;
  }
}

bool cloneSwlVaultWithPassword(Map<String, dynamic> payload) {
  final path = payload['path'] as String;
  final password = payload['password'] as String;
  final sourcePassword = payload['sourcePassword'] as String;
  final passwordHint = payload['passwordHint'] as String? ?? '';
  final baseBytes = Uint8List.fromList(payload['baseBytes'] as List<int>);
  final targetFile = File(path);
  SpbWalletDatabase? verification;
  try {
    if (targetFile.existsSync()) {
      throw StateError('Файл новой базы уже существует.');
    }
    targetFile.writeAsBytesSync(baseBytes, flush: true);
    WalletRekeyService.rekeyFile(
      targetFile.path,
      oldPassword: sourcePassword,
      newPassword: password,
    );
    verification = SpbWalletDatabase.open(targetFile.path, password);
    if (payload['renameNewWalletAboutFolder'] == true) {
      renameNewWalletAboutFolder(verification);
    }
    verification.savePasswordHint(passwordHint);
    verification.flushToDisk();
    verification.close(flush: false);
    verification = null;
    return true;
  } catch (_) {
    try {
      verification?.close(flush: false);
    } catch (_) {}
    try {
      if (targetFile.existsSync()) targetFile.deleteSync();
    } catch (_) {}
    rethrow;
  }
}

void renameNewWalletAboutFolder(SpbWalletDatabase wallet) {
  final categories = wallet.loadSnapshot().categories;
  final byId = {for (final category in categories) category.id: category};
  for (final category in categories) {
    if (category.name.trim().toLowerCase() != 'о программе spb wallet') {
      continue;
    }
    final names = <String>[category.name];
    var parentId = category.parentId;
    final visited = <String>{category.id};
    while (parentId.isNotEmpty && visited.add(parentId)) {
      final parent = byId[parentId];
      if (parent == null) break;
      names.insert(0, parent.name);
      parentId = parent.parentId;
    }
    wallet.renameCategory(
      names.join(' / '),
      'О программе Wallet',
      category.iconId,
      colorId: category.colorId,
    );
  }
}

bool createSwlVaultFromBaseFile(Map<String, dynamic> payload) =>
    cloneSwlVaultWithPassword({
      ...payload,
      'sourcePassword': '0000',
      'renameNewWalletAboutFolder': true,
    });

String? normalizeNewVaultDirectorySelection(
  String selectedPath,
  FileSystemEntityType entityType,
) {
  final path = selectedPath.trim();
  if (path.isEmpty || entityType == FileSystemEntityType.notFound) return null;
  if (entityType == FileSystemEntityType.file) return File(path).parent.path;
  return entityType == FileSystemEntityType.directory ? path : null;
}

/// Android and iOS keep vaults behind a system file provider: the app edits a
/// local working copy and the native side writes it back to the picked file.
bool get usesDocumentProviderVaults => Platform.isAndroid || Platform.isIOS;

/// Platforms that keep user-selected vaults behind a persistent native file
/// reference and edit a local working copy. macOS needs this in addition to
/// iOS/Android because sandbox access granted by the picker does not survive an
/// application restart when only the plain path is stored.
bool platformUsesPersistentVaultReferences(TargetPlatform platform) =>
    platform == TargetPlatform.android ||
    platform == TargetPlatform.iOS ||
    platform == TargetPlatform.macOS;

bool get usesPersistentVaultReferences =>
    platformUsesPersistentVaultReferences(defaultTargetPlatform);

bool shouldResumeAppleVaultUnlock(
  TargetPlatform platform, {
  required String? vaultUri,
  required String password,
}) =>
    (platform == TargetPlatform.iOS || platform == TargetPlatform.macOS) &&
    vaultUri != null &&
    vaultUri.isNotEmpty &&
    password.isNotEmpty;

String get documentProviderStorageLabel =>
    Platform.isIOS ? 'Файлы iPhone' : 'Android-хранилище';

bool get isDesktopFilePlatform =>
    Platform.isWindows || Platform.isLinux || Platform.isMacOS;

String? activeDesktopVaultPath;

String stableWalletPathKey(String path) {
  var hash = 0xcbf29ce484222325;
  for (final byte in utf8.encode(File(path).absolute.path)) {
    hash ^= byte;
    hash = (hash * 0x100000001b3) & 0x7fffffffffffffff;
  }
  return hash.toRadixString(16).padLeft(16, '0');
}

String normalizedFileIdentity(String path) {
  var normalized = File(path).absolute.path;
  try {
    if (FileSystemEntity.typeSync(normalized) !=
        FileSystemEntityType.notFound) {
      normalized = File(normalized).resolveSymbolicLinksSync();
    }
  } catch (_) {}
  return Platform.isWindows ? normalized.toLowerCase() : normalized;
}

bool pathsReferToSameFile(String first, String second) =>
    normalizedFileIdentity(first) == normalizedFileIdentity(second);

void ensureTargetIsNotActiveVault(String targetPath) {
  final activePath = activeDesktopVaultPath;
  if (isDesktopFilePlatform &&
      activePath != null &&
      pathsReferToSameFile(targetPath, activePath)) {
    throw StateError('Нельзя перезаписывать открытую базу другим файлом.');
  }
}

String safeFileComponent(String value) {
  final cleaned = value
      .replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1f]'), '_')
      .trim()
      .replaceAll(RegExp(r'^\.+$'), '_');
  return cleaned.length <= 120 ? cleaned : cleaned.substring(0, 120);
}

File siblingOperationFile(File target, String marker) => File(
      '${target.parent.path}${Platform.pathSeparator}'
      '.${target.uri.pathSegments.last}.$marker-'
      '${DateTime.now().microsecondsSinceEpoch}-$pid',
    );

Future<void> flushFile(File file) async {
  final handle = await file.open(mode: FileMode.append);
  try {
    await handle.flush();
  } finally {
    await handle.close();
  }
}

Future<void> recoverInterruptedAtomicReplace(File target) async {
  if (target.existsSync() || !target.parent.existsSync()) return;
  final prefix = '.${target.uri.pathSegments.last}.walletaps-backup-';
  final backups = target.parent
      .listSync(followLinks: false)
      .whereType<File>()
      .where((file) => file.uri.pathSegments.last.startsWith(prefix))
      .toList()
    ..sort((a, b) => b.lastModifiedSync().compareTo(a.lastModifiedSync()));
  if (backups.isNotEmpty) await backups.first.rename(target.path);
}

Future<void> replacePreparedFileAtomically(File prepared, File target) async {
  if (prepared.parent.absolute.path != target.parent.absolute.path) {
    throw StateError('Временный и целевой файлы должны находиться рядом.');
  }
  if (!prepared.existsSync() || prepared.lengthSync() == 0) {
    throw StateError('Подготовленный файл отсутствует или пуст.');
  }
  File? displaced;
  if (target.existsSync()) {
    displaced = siblingOperationFile(target, 'walletaps-backup');
    await target.rename(displaced.path);
  }
  try {
    await prepared.rename(target.path);
  } catch (_) {
    if (!target.existsSync() && (displaced?.existsSync() ?? false)) {
      await displaced!.rename(target.path);
    }
    rethrow;
  }
  if (displaced?.existsSync() ?? false) {
    try {
      await displaced!.delete();
    } on FileSystemException {
      // The replacement is already complete. Leaving an extra backup is safer
      // than reporting a failed save after the target was committed.
    }
  }
}

Future<void> writeBytesAtomically(File target, Uint8List bytes) async {
  if (!target.parent.existsSync()) target.parent.createSync(recursive: true);
  final temporary = siblingOperationFile(target, 'walletaps-write');
  try {
    await temporary.writeAsBytes(bytes, flush: true);
    if (temporary.lengthSync() != bytes.length) {
      throw StateError('Размер записанного файла не совпадает с ожидаемым.');
    }
    await replacePreparedFileAtomically(temporary, target);
  } finally {
    try {
      if (temporary.existsSync()) await temporary.delete();
    } on FileSystemException {
      // A stale temporary file is harmless and can be cleaned up later.
    }
  }
}

Future<void> copyFileAtomically(File source, File target) async {
  if (!source.existsSync() || source.lengthSync() == 0) {
    throw StateError('Исходный файл отсутствует или пуст.');
  }
  if (!target.parent.existsSync()) target.parent.createSync(recursive: true);
  final temporary = siblingOperationFile(target, 'walletaps-copy');
  try {
    await source.copy(temporary.path);
    await flushFile(temporary);
    if (temporary.lengthSync() != source.lengthSync()) {
      throw StateError('Копирование файла завершилось не полностью.');
    }
    await replacePreparedFileAtomically(temporary, target);
  } finally {
    try {
      if (temporary.existsSync()) await temporary.delete();
    } on FileSystemException {
      // A stale temporary file is harmless and can be cleaned up later.
    }
  }
}

Future<void> backupWalletAtomically(
  SpbWalletDatabase wallet,
  File target,
) async {
  if (!target.parent.existsSync()) target.parent.createSync(recursive: true);
  final temporary = siblingOperationFile(target, 'walletaps-snapshot');
  try {
    await wallet.backupTo(temporary.path);
    if (!SpbWalletDatabase.isStructurallyValid(temporary.path)) {
      throw StateError('Снимок базы не прошёл проверку SQLite.');
    }
    await replacePreparedFileAtomically(temporary, target);
  } finally {
    try {
      if (temporary.existsSync()) await temporary.delete();
    } on FileSystemException {
      // A stale temporary file is harmless and can be cleaned up later.
    }
  }
}

Future<File> createTemporaryWalletSnapshot(
  SpbWalletDatabase wallet,
  String marker,
) async {
  final safeMarker = safeFileComponent(marker);
  final file = File(
    '${Directory.systemTemp.path}${Platform.pathSeparator}'
    'wallet_aps_${safeMarker}_${DateTime.now().microsecondsSinceEpoch}-$pid.swl',
  );
  await wallet.backupTo(file.path);
  if (!SpbWalletDatabase.isStructurallyValid(file.path)) {
    try {
      file.deleteSync();
    } on FileSystemException {
      // The invalid temporary file is never used as a source.
    }
    throw StateError('Временный снимок базы не прошёл проверку SQLite.');
  }
  return file;
}

Map<String, String> parseWindowsSubstMappings(String output) {
  final result = <String, String>{};
  final pattern = RegExp(r'^([A-Za-z]):\\:\s*=>\s*(.+)$');
  for (final line in output.split(RegExp(r'\r?\n'))) {
    final match = pattern.firstMatch(line.trim());
    if (match == null) continue;
    result[match.group(1)!.toUpperCase()] = match.group(2)!.trim();
  }
  return result;
}

String? resolveWindowsSubstPath(
  String path,
  Map<String, String> mappings,
) {
  if (path.length < 3 || path[1] != ':' || !r'\/'.contains(path[2])) {
    return null;
  }
  final target = mappings[path[0].toUpperCase()];
  if (target == null || target.isEmpty) return null;
  final root =
      target.endsWith('\\') ? target.substring(0, target.length - 1) : target;
  final relative = path.substring(3).replaceAll('/', '\\');
  return relative.isEmpty ? root : '$root\\$relative';
}

int passwordStrengthScore(String password) {
  if (password.isEmpty) {
    return 0;
  }
  var score = 1;
  if (password.length >= 8) score++;
  if (password.length >= 12) score++;
  if (RegExp(r'[a-zа-я]').hasMatch(password) &&
      RegExp(r'[A-ZА-Я]').hasMatch(password)) {
    score++;
  }
  if (RegExp(r'\d').hasMatch(password) &&
      RegExp(r'[^A-Za-zА-Яа-я0-9]').hasMatch(password)) {
    score++;
  }
  return score.clamp(0, 5);
}

String normalizeUrlInput(String value) {
  final trimmed = value.trim();
  if (RegExp(r'^https?://$', caseSensitive: false).hasMatch(trimmed)) {
    return '';
  }
  if (trimmed.isEmpty ||
      RegExp(r'^[a-zA-Z][a-zA-Z0-9+.-]*://').hasMatch(trimmed)) {
    return trimmed;
  }
  return 'https://$trimmed';
}

String initialCardFieldText(FieldDefinition field, String value) {
  if (field.type == 'url' && value.trim().isEmpty) return 'http://';
  return value;
}

String formatDateInput(DateTime date) {
  final day = date.day.toString().padLeft(2, '0');
  final month = date.month.toString().padLeft(2, '0');
  final year = date.year.toString().padLeft(4, '0');
  return '$day.$month.$year';
}

DateTime? parseDateInput(String value) {
  final trimmed = value.trim();
  final dotted = RegExp(r'^(\d{2})\.(\d{2})\.(\d{4})$').firstMatch(trimmed);
  if (dotted != null) {
    final day = int.parse(dotted.group(1)!);
    final month = int.parse(dotted.group(2)!);
    final year = int.parse(dotted.group(3)!);
    return validDate(year, month, day);
  }
  final iso = RegExp(r'^(\d{4})-(\d{2})(?:-(\d{2}))?$').firstMatch(trimmed);
  if (iso != null) {
    final year = int.parse(iso.group(1)!);
    final month = int.parse(iso.group(2)!);
    final day = int.parse(iso.group(3) ?? '1');
    return validDate(year, month, day);
  }
  return null;
}

DateTime? validDate(int year, int month, int day) {
  if (year < 1 || month < 1 || month > 12 || day < 1) return null;
  final date = DateTime(year, month, day);
  if (date.year != year || date.month != month || date.day != day) {
    return null;
  }
  return date;
}

class DateTextInputFormatter extends TextInputFormatter {
  @override
  TextEditingValue formatEditUpdate(
    TextEditingValue oldValue,
    TextEditingValue newValue,
  ) {
    var digits = newValue.text.replaceAll(RegExp(r'\D'), '');
    final removedAutomaticDot = newValue.text.length < oldValue.text.length &&
        oldValue.text.endsWith('.') &&
        newValue.text == oldValue.text.substring(0, oldValue.text.length - 1);
    if (removedAutomaticDot && digits.isNotEmpty) {
      digits = digits.substring(0, digits.length - 1);
    }
    final trimmed = digits.length > 8 ? digits.substring(0, 8) : digits;
    final buffer = StringBuffer();
    if (trimmed.isNotEmpty) {
      buffer.write(trimmed.substring(0, min(2, trimmed.length)));
    }
    if (trimmed.length >= 2) buffer.write('.');
    if (trimmed.length > 2) {
      buffer.write(trimmed.substring(2, min(4, trimmed.length)));
    }
    if (trimmed.length >= 4) buffer.write('.');
    if (trimmed.length > 4) buffer.write(trimmed.substring(4));
    final text = buffer.toString();
    return TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
  }
}

class VaultShell extends StatefulWidget {
  const VaultShell({
    this.initiallyUnlocked = false,
    this.initialVaultPath,
    this.onExitRequested,
    super.key,
  });

  final bool initiallyUnlocked;
  final String? initialVaultPath;
  final Future<void> Function()? onExitRequested;

  @override
  State<VaultShell> createState() => _VaultShellState();
}

class _VaultShellState extends State<VaultShell> with WidgetsBindingObserver {
  final vaultNameController = TextEditingController(text: 'личная');
  final passwordController = TextEditingController();
  final confirmController = TextEditingController();
  final searchController = TextEditingController();
  final passwordFocusNode = FocusNode(debugLabel: 'vaultPassword');
  final spbCentralWorkspaceFocusNode =
      FocusNode(debugLabel: 'spbCentralWorkspace');

  EntryMode entryMode = EntryMode.openSwl;
  bool showPassword = false;
  bool loginHintVisible = false;
  String loginPasswordHint = '';
  bool unlocked = false;
  bool creatingVault = false;
  String? configuredWindowMode;
  String? configuredMainWindowTitle;
  VirtualKeyboardMode virtualKeyboardMode = VirtualKeyboardMode.numeric;

  /// Light/Dark narrow shell only: the "База" tab is shown. Never stored.
  bool modernVaultTabOpen = false;

  /// Light/Dark wide shell only: splitter under the mouse pointer.
  String? modernHoveredSplitter;
  String? message;
  String? spbWalletPath;
  String? spbWalletUri;
  int _vaultSourceSelection = 0;
  int _pendingVaultDocuments = 0;
  String? spbWalletDisplayPath;
  bool spbWalletWritable = true;
  bool spbWritePending = false;
  bool vaultDirty = false;
  bool spbRecoveredWorkingCopy = false;
  bool desktopWalletRecovered = false;
  Future<bool>? _spbWriteInFlight;
  bool _spbForceWriteQueued = false;
  int _vaultChangeGeneration = 0;
  SpbWalletDatabase? spbWallet;
  String templateFilter = '';
  String templateSearchQuery = '';
  String sortMode = 'modified_desc';
  String? selectedItemId;
  final Set<String> selectedItemIds = {};
  final List<String> recentlyOpenedItemIds = [];
  String selectedCategoryPath = '';
  String? selectedCategoryId;
  bool mobileTemplatesOpen = false;
  bool iconLibraryOpen = false;
  bool iconLibraryLoading = false;
  Future<int>? spbIconTotalFuture;
  Future<void>? spbIconTotalLibrary;
  List<String>? spbIconTotalThirdPartyAssets;
  Object? iconLibraryLoadError;
  IconCatalogKind selectedIconCatalog = IconCatalogKind.spb;
  String? selectedManagedIconId;
  String? selectedTemplateId;
  String? lastCreatedCardTemplateId;
  final Set<String> selectedTemplateIds = {};
  String? selectedTemplateFolder;
  final Set<String> expandedTemplateFolders = {};
  List<SpbWalletTemplateFolder> templateFolderSettings = [];
  int mobilePane = 0;
  bool rootTreeExpanded = true;
  final Set<String> expandedCategoryPaths = {};
  double? spbNavigatorWidth;
  double? spbActionsPanelWidth;
  String spbSubmittedSearchQuery = '';
  bool spbExactSearch = false;
  bool spbTasksExpanded = true;
  bool spbFoundExpanded = true;
  bool spbFrequentExpanded = true;
  bool spbObjectMenuPointerActive = false;
  bool spbContextMenuOpen = false;
  final GlobalKey spbSessionUndoButtonKey = GlobalKey();
  final GlobalKey spbSessionTrashButtonKey = GlobalKey();
  final ScrollController spbNavigatorScrollController = ScrollController();
  final ScrollController spbTreeHorizontalScrollController = ScrollController();
  final ScrollController spbFolderGridScrollController = ScrollController();
  final ScrollController spbTemplateGridScrollController = ScrollController();
  final ScrollController spbIconGridScrollController = ScrollController();
  final GlobalKey spbCardMarqueeWorkspaceKey = GlobalKey();
  final Map<String, GlobalKey> spbGridEntryKeys = {};
  Offset? spbCardMarqueeStartGlobal;
  Offset? spbCardMarqueeCurrentGlobal;
  final Set<String> spbCardMarqueeBaseSelection = {};
  final ScrollController spbFoundScrollController = ScrollController();
  final ScrollController spbActionsPanelScrollController = ScrollController();
  final ScrollController spbMobileActionsScrollController = ScrollController();
  Timer? inactivityTimer;
  Timer? inactivityCountdownTimer;
  int inactivitySecondsRemaining = 15;
  bool inactivityWarningVisible = false;
  Timer? lockedExitTimer;
  Timer? lockedExitCountdownTimer;
  int lockedExitSecondsRemaining = 30;
  bool lockedExitWarningVisible = false;
  Timer? passwordUnlockDebounce;
  bool automaticUnlockInProgress = false;
  bool closingForInactivity = false;
  Future<bool> Function()? saveEditorForInactivity;
  ModalRoute<bool>? inactivityWarningRoute;
  bool exitInProgress = false;
  bool _savingWorkingCopy = false;
  DateTime lastUserActivityAt = DateTime.now();

  List<CardTemplate> templates = builtInTemplates();
  List<SecretItem> items = [];
  Map<String, CardTemplate> templatesById = {};
  Map<String, SecretItem> itemsById = {};
  List<SpbWalletCardLoadFailure> cardLoadFailures = [];
  WalletLoadReport walletLoadReport = const WalletLoadReport([]);
  List<ExistingVault> recentVaults = [];
  final Map<String, String> spbIconIdByUiIcon = {};
  Map<String, String> categoryIconsByPath = {};
  Map<String, String> categoryColorsByPath = {};
  Map<String, String> categoryIdsByPath = {};
  Map<String, String> categoryPathsById = {};
  Set<String> categoryPaths = {};
  final Set<String> revealed = {};
  final List<SessionTrashEntry> sessionTrash = [];
  final Set<String> sessionTrashCardIds = {};
  final Set<String> sessionTrashFolderPaths = {};
  final Set<String> sessionTrashTemplateIds = {};
  final List<SessionUndoEntry> sessionUndoHistory = [];
  bool sessionUndoInProgress = false;

  bool get createMode => entryMode == EntryMode.createSwl;

  String get normalizedVaultBaseName {
    final rawName = vaultNameController.text.trim().replaceAll(
          RegExp(r'\.swl$', caseSensitive: false),
          '',
        );
    final safeName = rawName.isEmpty ? 'personal' : rawName;
    return safeName.replaceAll(RegExp(r'[^\wа-яА-ЯёЁ.-]+', unicode: true), '_');
  }

  Future<File> swlVaultFile() async {
    final directory = await appVaultDirectory();
    return File('${directory.path}/$normalizedVaultBaseName.swl');
  }

  Future<File> recentVaultsFile() async {
    final stateDirectory = await appStateDirectory();
    final current = File('${stateDirectory.path}/wallet_aps_recent_swl.json');
    if (!current.existsSync()) {
      // One-time compatibility copy for installations created before renaming.
      final legacy = File('${stateDirectory.path}/actitpass_recent_swl.json');
      if (legacy.existsSync()) {
        await legacy.copy(current.path);
      }
    }
    return current;
  }

  Future<Directory> appStateDirectory() => resolveAppStateDirectory();

  Future<Directory> appVaultDirectory() async {
    final base = Platform.isAndroid
        ? await appStateDirectory()
        : await getApplicationDocumentsDirectory();
    final directory = Directory('${base.path}/Wallet APS');
    if (!directory.existsSync()) {
      directory.createSync(recursive: true);
    }
    return directory;
  }

  bool isAndroidCacheWalletPath(String path) =>
      (Platform.isAndroid && path.contains('/cache/spbwallet_')) ||
      (Platform.isIOS && path.contains('/Caches/spbwallet_'));

  @override
  void initState() {
    super.initState();
    templatesById = indexEntitiesById(templates, (template) => template.id);
    WidgetsBinding.instance.addObserver(this);
    unlocked = widget.initiallyUnlocked;
    appUserActivityPulse.addListener(recordAppWideUserActivity);
    final initialVaultPath = widget.initialVaultPath;
    if (initialVaultPath != null && initialVaultPath.isNotEmpty) {
      spbWalletPath = initialVaultPath;
      spbWalletDisplayPath = initialVaultPath;
      vaultNameController.text = _vaultTitleFromPath(initialVaultPath);
    }
    searchController.addListener(() => setState(() {}));
    passwordController.addListener(scheduleAutomaticUnlock);
    loadRecentVaults();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        passwordFocusNode.requestFocus();
        initializeExternalWalletHandling();
        initializeWindowHandling();
      }
    });
  }

  void initializeWindowHandling() {
    if (!Platform.isWindows && !Platform.isLinux) return;
    windowChannel.setMethodCallHandler((call) async {
      if (call.method == 'requestClose') {
        await exitApplication();
      }
    });
  }

  Future<void> initializeExternalWalletHandling() async {
    if (!Platform.isAndroid) return;
    spbWalletChannel.setMethodCallHandler((call) async {
      if (call.method != 'openWallet' || call.arguments is! Map) return;
      await applyExternalAndroidWallet(
        Map<Object?, Object?>.from(call.arguments as Map),
      );
    });
    try {
      final launchWallet = await _loadVaultDocument('getLaunchWallet');
      if (launchWallet != null) {
        await applyExternalAndroidWallet(launchWallet);
      }
    } on MissingPluginException {
      // Widget tests and non-Android targets do not provide this channel.
    }
  }

  Future<Map<String, Object?>?> _loadVaultDocument(
    String method, [
    Map<String, Object?>? arguments,
  ]) async {
    setState(() => _pendingVaultDocuments++);
    try {
      return await spbWalletChannel.invokeMapMethod<String, Object?>(
        method,
        arguments,
      );
    } finally {
      if (mounted) setState(() => _pendingVaultDocuments--);
    }
  }

  Future<void> applyExternalAndroidWallet(Map<Object?, Object?> wallet) async {
    final path = wallet['localPath']?.toString();
    if (path == null || path.isEmpty || !mounted) return;
    if (unlocked || spbWallet != null) {
      final closed = await closeCurrentVaultForPasswordPrompt();
      if (!closed || !mounted) return;
    }
    final displayName =
        wallet['displayName']?.toString() ?? _vaultTitleFromPath(path);
    final uri = wallet['uri']?.toString();
    setState(() {
      entryMode = EntryMode.openSwl;
      spbWalletPath = path;
      spbWalletUri = uri;
      spbWalletWritable = wallet['writable'] != false;
      spbRecoveredWorkingCopy = wallet['recovered'] == true;
      spbWritePending = spbRecoveredWorkingCopy;
      spbWalletDisplayPath = wallet['displayPath']?.toString() ?? uri ?? path;
      vaultNameController.text = displayName;
      passwordController.clear();
      message = null;
    });
    if (uri != null && uri.isNotEmpty && wallet['persisted'] != false) {
      await rememberRecentVaultEntry(
        ExistingVault(
          title: displayName,
          uri: uri,
          displayPath: spbWalletDisplayPath,
        ),
      );
    }
    passwordFocusNode.requestFocus();
  }

  void synchronizeWindowMode() {
    if (!Platform.isWindows) return;
    final desiredMode = unlocked
        ? 'main'
        : message == null && !loginHintVisible
            ? 'login'
            : 'loginExpanded';
    final mainTitle = unlocked ? selectedVaultTitle : null;
    if (configuredWindowMode == desiredMode &&
        (!unlocked || configuredMainWindowTitle == mainTitle)) {
      return;
    }
    configuredWindowMode = desiredMode;
    configuredMainWindowTitle = mainTitle;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (unlocked) {
        configureMainWindow();
      } else {
        configureLoginWindow(expanded: message != null);
      }
    });
  }

  Future<void> configureLoginWindow({bool expanded = false}) async {
    if (!Platform.isWindows) return;
    try {
      await windowChannel.invokeMethod<void>(
        expanded ? 'showLoginExpanded' : 'showLogin',
      );
    } on MissingPluginException {
      // Other Flutter targets do not provide the Win32 window channel.
    }
  }

  Future<void> configureMainWindow() async {
    if (!Platform.isWindows) return;
    try {
      await windowChannel.invokeMethod<void>('showMain', selectedVaultTitle);
    } on MissingPluginException {
      // Other Flutter targets do not provide the Win32 window channel.
    }
  }

  Future<void> startLoginWindowDrag() async {
    if (!Platform.isWindows) return;
    try {
      await windowChannel.invokeMethod<void>('startDrag');
    } on MissingPluginException {
      // Other Flutter targets do not provide the Win32 window channel.
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    appUserActivityPulse.removeListener(recordAppWideUserActivity);
    if (Platform.isWindows || Platform.isLinux) {
      windowChannel.setMethodCallHandler(null);
    }
    inactivityTimer?.cancel();
    inactivityCountdownTimer?.cancel();
    lockedExitTimer?.cancel();
    lockedExitCountdownTimer?.cancel();
    purgeSessionTrashFromDatabase();
    persistVaultState();
    clearSessionUndoHistory();
    spbWallet?.close(flush: vaultDirty);
    if (activeDesktopVaultPath == spbWalletPath) {
      activeDesktopVaultPath = null;
    }
    passwordUnlockDebounce?.cancel();
    vaultNameController.dispose();
    passwordController.dispose();
    confirmController.dispose();
    searchController.dispose();
    spbNavigatorScrollController.dispose();
    spbTreeHorizontalScrollController.dispose();
    spbFolderGridScrollController.dispose();
    spbTemplateGridScrollController.dispose();
    spbIconGridScrollController.dispose();
    spbFoundScrollController.dispose();
    spbActionsPanelScrollController.dispose();
    spbMobileActionsScrollController.dispose();
    passwordFocusNode.dispose();
    spbCentralWorkspaceFocusNode.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.detached) {
      purgeSessionTrashFromDatabase();
    }
    // The system Save As picker backgrounds the app. Exporting a recovery
    // copy must not trigger another write to the original document.
    if (_savingWorkingCopy) return;
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached) {
      persistVaultState();
      unawaited(writeBackSpbWallet());
    }
    if (state == AppLifecycleState.resumed) {
      final idleFor = DateTime.now().difference(lastUserActivityAt);
      if (unlocked && idleFor >= const Duration(minutes: 3)) {
        // Lock first even after a long suspension so any open editor is saved.
        unawaited(closeAfterInactivity());
      } else if (unlocked &&
          idleFor >= const Duration(minutes: 2, seconds: 45)) {
        unawaited(showInactivityWarning());
      } else if (!unlocked && idleFor >= const Duration(minutes: 5)) {
        unawaited(exitApplication());
      }
    }
  }

  void persistVaultState() {
    final wallet = spbWallet;
    if (wallet == null || !vaultDirty) return;
    wallet.saveRecentlyOpenedCardIds(recentlyOpenedItemIds);
    wallet.flushToDisk();
  }

  void markVaultDirty() {
    vaultDirty = true;
    spbWritePending = true;
    _vaultChangeGeneration++;
  }

  Future<SessionUndoEntry> captureSessionUndo(
    String label,
    String iconId,
  ) async {
    final wallet = spbWallet;
    if (wallet == null) {
      throw StateError('База данных не открыта.');
    }
    return SessionUndoEntry(
      label: label,
      iconId: iconId,
      databaseSnapshot: await wallet.createUndoSnapshot(),
      trash: List<SessionTrashEntry>.from(sessionTrash),
      trashCardIds: Set<String>.from(sessionTrashCardIds),
      trashFolderPaths: Set<String>.from(sessionTrashFolderPaths),
      trashTemplateIds: Set<String>.from(sessionTrashTemplateIds),
    );
  }

  void commitSessionUndo(SessionUndoEntry entry) {
    sessionUndoHistory.add(entry);
    while (sessionUndoHistory.length > 12) {
      // Keep the session's starting snapshot for "undo all".
      sessionUndoHistory.removeAt(1).databaseSnapshot.dispose();
    }
    if (mounted) setState(() {});
  }

  void discardSessionUndo(SessionUndoEntry? entry) {
    entry?.databaseSnapshot.dispose();
  }

  void clearSessionUndoHistory() {
    for (final entry in sessionUndoHistory) {
      entry.databaseSnapshot.dispose();
    }
    sessionUndoHistory.clear();
  }

  Future<void> restoreSessionUndoAt(int index,
      {bool allChanges = false}) async {
    final wallet = spbWallet;
    if (wallet == null ||
        sessionUndoInProgress ||
        index < 0 ||
        index >= sessionUndoHistory.length) {
      return;
    }
    sessionUndoInProgress = true;
    final entry = sessionUndoHistory[index];
    try {
      await wallet.restoreUndoSnapshot(entry.databaseSnapshot);
      sessionTrash
        ..clear()
        ..addAll(entry.trash);
      sessionTrashCardIds
        ..clear()
        ..addAll(entry.trashCardIds);
      sessionTrashFolderPaths
        ..clear()
        ..addAll(entry.trashFolderPaths);
      sessionTrashTemplateIds
        ..clear()
        ..addAll(entry.trashTemplateIds);
      for (final removed in sessionUndoHistory.sublist(
        index,
        sessionUndoHistory.length,
      )) {
        removed.databaseSnapshot.dispose();
      }
      sessionUndoHistory.removeRange(index, sessionUndoHistory.length);
      markVaultDirty();
      final written = await writeBackSpbWallet();
      final snapshot = wallet.loadSnapshot();
      if (!mounted) return;
      setState(() {
        applySpbSnapshot(snapshot);
        if (selectedItemId != null &&
            !items.any((item) => item.id == selectedItemId)) {
          selectedItemId = null;
        }
        if (selectedTemplateId != null &&
            !templates.any((template) => template.id == selectedTemplateId)) {
          selectedTemplateId = null;
        }
        if (written) message = null;
      });
      showSpbOperationMessage(allChanges
          ? 'Отменены все изменения этой сессии'
          : 'Отменено: ${entry.label}');
    } catch (error) {
      showSpbOperationMessage('Не удалось отменить изменение: $error');
    } finally {
      sessionUndoInProgress = false;
    }
  }

  bool isPathInSessionTrash(String path) {
    final normalized = path.trim();
    return sessionTrashFolderPaths.any(
      (folderPath) =>
          normalized == folderPath || normalized.startsWith('$folderPath / '),
    );
  }

  void purgeSessionTrashFromDatabase() {
    final wallet = spbWallet;
    if (wallet == null || sessionTrash.isEmpty) {
      sessionTrash.clear();
      sessionTrashCardIds.clear();
      sessionTrashFolderPaths.clear();
      sessionTrashTemplateIds.clear();
      return;
    }
    markVaultDirty();
    final rootFolders = sessionTrashFolderPaths.where(
      (path) => !sessionTrashFolderPaths.any(
        (other) => other != path && path.startsWith('$other / '),
      ),
    );
    for (final path in rootFolders) {
      wallet.deleteCategory(path);
    }
    for (final cardId in sessionTrashCardIds) {
      wallet.deleteCard(cardId);
    }
    for (final templateId in sessionTrashTemplateIds) {
      wallet.deleteTemplate(templateId);
    }
    sessionTrash.clear();
    sessionTrashCardIds.clear();
    sessionTrashFolderPaths.clear();
    sessionTrashTemplateIds.clear();
    wallet.flushToDisk();
  }

  Future<bool> finalizeSessionTrash() async {
    purgeSessionTrashFromDatabase();
    return writeBackSpbWallet();
  }

  Future<void> exitToPasswordPrompt() async {
    final closed = await closeCurrentVaultForPasswordPrompt();
    if (!closed || !mounted) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) passwordFocusNode.requestFocus();
    });
  }

  void scheduleAutomaticUnlock() {
    passwordUnlockDebounce?.cancel();
    if (unlocked ||
        entryMode != EntryMode.openSwl ||
        spbWalletPath == null ||
        spbWalletPath!.isEmpty ||
        passwordController.text.isEmpty) {
      return;
    }
    passwordUnlockDebounce = Timer(
      const Duration(milliseconds: 180),
      () => unlock(automatic: true),
    );
  }

  Future<void> unlock({bool automatic = false}) async {
    if (automatic && automaticUnlockInProgress) return;
    final password = passwordController.text;
    if (entryMode == EntryMode.openSwl) {
      if (spbWalletPath == null || spbWalletPath!.isEmpty) {
        setState(() => message = 'Выберите файл базы.');
        return;
      }
      try {
        if (automatic) automaticUnlockInProgress = true;
        await loadSpb64PngIconAssets();
        if (spbWallet != null) {
          final saved = await finalizeSessionTrash();
          if (!saved) return;
        }
        clearSessionUndoHistory();
        spbWallet?.close(flush: vaultDirty);
        final directDesktopVault =
            isDesktopFilePlatform && spbWalletUri == null;
        final opened = directDesktopVault
            ? await openDesktopWalletWithRecovery(spbWalletPath!, password)
            : (
                wallet: SpbWalletDatabase.open(spbWalletPath!, password),
                recovered: false,
              );
        final wallet = opened.wallet;
        final snapshot = wallet.loadSnapshot();
        final integrityReport = wallet.inspectIntegrity();
        spbWallet = wallet;
        if (directDesktopVault) activeDesktopVaultPath = spbWalletPath;
        desktopWalletRecovered = opened.recovered;
        vaultDirty = false;
        spbIconIdByUiIcon.clear();
        setState(() {
          applySpbSnapshot(snapshot);
          selectedItemId = items.isEmpty ? null : items.first.id;
          unlocked = true;
          lastUserActivityAt = DateTime.now();
          message =
              integrityReport.hasProblems ? integrityReport.userMessage : null;
        });
        lastUserActivityAt = DateTime.now();
        passwordUnlockDebounce?.cancel();
        passwordController.clear();
        confirmController.clear();
        if (!usesPersistentVaultReferences || spbWalletUri == null) {
          await rememberRecentVault(spbWalletPath!);
        }
        if (spbRecoveredWorkingCopy) {
          final restored = await writeBackSpbWallet(force: true);
          if (restored) {
            spbRecoveredWorkingCopy = false;
            showSpbOperationMessage(
              'База восстановлена из внутренней резервной копии и записана в исходный файл.',
            );
          }
        }
        if (directDesktopVault) {
          final backedUp = await writeBackSpbWallet(force: true);
          if (desktopWalletRecovered && backedUp) {
            desktopWalletRecovered = false;
            showSpbOperationMessage(
              'Повреждённая база восстановлена из внутренней резервной копии.',
            );
          }
        }
      } catch (error) {
        if (!automatic) {
          passwordController.clear();
          setState(
            () => message =
                'Не удалось открыть базу. Проверьте правильность пароля.',
          );
          passwordFocusNode.requestFocus();
        }
      } finally {
        if (automatic) automaticUnlockInProgress = false;
      }
      return;
    }
    if (createMode && password != confirmController.text) {
      setState(() => message = 'Пароли не совпадают.');
      return;
    }
    if (createMode) {
      if (creatingVault) return;
      setState(() {
        creatingVault = true;
        message = null;
      });
      await WidgetsBinding.instance.endOfFrame;
      await Future<void>.delayed(const Duration(milliseconds: 16));
      try {
        await createSwlVault(password);
        passwordController.clear();
        confirmController.clear();
      } catch (error) {
        setState(() => message = 'Не удалось создать базу: $error');
      } finally {
        if (mounted) {
          setState(() => creatingVault = false);
        }
      }
      return;
    }
  }

  Future<bool> closeCurrentVaultForPasswordPrompt() async {
    passwordUnlockDebounce?.cancel();
    automaticUnlockInProgress = false;
    if (spbWallet != null) {
      final saved = await finalizeSessionTrash();
      if (!saved) return false;
    }
    clearSessionUndoHistory();
    spbWallet?.close(flush: vaultDirty);
    spbWallet = null;
    if (isDesktopFilePlatform) activeDesktopVaultPath = null;
    vaultDirty = false;
    spbWritePending = false;
    spbRecoveredWorkingCopy = false;
    desktopWalletRecovered = false;
    lastCreatedCardTemplateId = null;
    passwordController.clear();
    confirmController.clear();
    revealed.clear();
    loginHintVisible = false;
    loginPasswordHint = '';
    showPassword = false;
    if (!mounted) return true;
    setState(() {
      _vaultSourceSelection++;
      unlocked = false;
      entryMode = EntryMode.openSwl;
      mobileTemplatesOpen = false;
      iconLibraryOpen = false;
      mobilePane = 0;
      message = null;
    });
    return true;
  }

  Future<void> pickSpbWalletFile() async {
    if (usesPersistentVaultReferences) {
      try {
        final picked = await _loadVaultDocument('pickSpbWallet');
        if (picked == null) return;
        final path = picked['localPath']?.toString();
        if (path == null || path.isEmpty) return;
        final closed = await closeCurrentVaultForPasswordPrompt();
        if (!closed || !mounted) return;
        setState(() {
          spbWalletPath = path;
          spbWalletUri = picked['uri']?.toString();
          spbWalletWritable = picked['writable'] != false;
          spbRecoveredWorkingCopy = picked['recovered'] == true;
          spbWritePending = spbRecoveredWorkingCopy;
          spbWalletDisplayPath =
              picked['displayPath']?.toString() ?? spbWalletUri;
          vaultNameController.text = picked['displayName']?.toString() ??
              File(path).uri.pathSegments.last;
          message = null;
        });
        final uri = spbWalletUri;
        if (uri != null && uri.isNotEmpty && picked['persisted'] != false) {
          await rememberRecentVaultEntry(
            ExistingVault(
              title: vaultNameController.text,
              uri: uri,
              displayPath: spbWalletDisplayPath,
            ),
          );
        } else if (picked['persisted'] == false) {
          showSpbOperationMessage(
            'Поставщик файла не разрешил постоянный доступ. После '
            'перезапуска файл потребуется выбрать снова.',
          );
        }
        if (picked['recovered'] == true) {
          showSpbOperationMessage(
            'Исходный файл пуст или повреждён. Открыта последняя внутренняя резервная копия.',
          );
        }
      } catch (error) {
        setState(() => message = 'Не удалось выбрать файл базы: $error');
      }
      return;
    }
    final result = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: const ['swl', 'db', 'sqlite'],
      withData: false,
    );
    final path = result?.files.single.path;
    if (path == null) return;
    final closed = await closeCurrentVaultForPasswordPrompt();
    if (!closed || !mounted) return;
    setState(() {
      spbWalletPath = path;
      spbWalletUri = null;
      spbRecoveredWorkingCopy = false;
      spbWritePending = false;
      spbWalletDisplayPath = path;
      vaultNameController.text = File(path).uri.pathSegments.last;
      message = null;
    });
    await rememberRecentVault(path);
  }

  Future<void> loadRecentVaults() async {
    final found = <ExistingVault>[];
    try {
      final file = await recentVaultsFile();
      if (file.existsSync()) {
        final decoded = jsonDecode(await file.readAsString()) as List<dynamic>;
        for (final raw in decoded) {
          ExistingVault? vault;
          if (raw is String) {
            final file = File(raw);
            if (isAndroidCacheWalletPath(file.path)) continue;
            if (!file.existsSync() ||
                !file.path.toLowerCase().endsWith('.swl')) {
              continue;
            }
            vault = ExistingVault(
              title: _vaultTitleFromPath(file.path),
              path: file.path,
              displayPath: file.path,
            );
          } else if (raw is Map<String, dynamic>) {
            vault = ExistingVault.fromJson(raw);
            if (vault.uri == null) {
              final path = vault.path;
              if (path == null || isAndroidCacheWalletPath(path)) continue;
              if (!File(path).existsSync() ||
                  !path.toLowerCase().endsWith('.swl')) {
                continue;
              }
            }
          } else if (raw is Map) {
            vault = ExistingVault.fromJson(Map<String, dynamic>.from(raw));
          }
          if (vault == null) continue;
          if (found.any((entry) => entry.key == vault!.key)) {
            continue;
          }
          found.add(vault);
        }
      }
    } catch (_) {}
    if (!mounted) return;
    setState(() => recentVaults = found);
    if (found.isNotEmpty &&
        !unlocked &&
        entryMode == EntryMode.openSwl &&
        (spbWalletPath == null || spbWalletPath!.isEmpty)) {
      await chooseExistingVault(found.first);
    }
  }

  Future<void> rememberRecentVault(String path) async {
    if (path.isEmpty) return;
    if (isAndroidCacheWalletPath(path)) return;
    await rememberRecentVaultEntry(
      ExistingVault(
        title: _vaultTitleFromPath(path),
        path: path,
        displayPath: path,
      ),
    );
  }

  Future<void> rememberRecentVaultEntry(ExistingVault vault) async {
    final entries = [
      vault,
      ...recentVaults.where((entry) => entry.key != vault.key).where(
            (entry) =>
                entry.uri != null ||
                (entry.path != null && !isAndroidCacheWalletPath(entry.path!)),
          ),
    ].take(8).toList();
    final file = await recentVaultsFile();
    await file.writeAsString(
      const JsonEncoder.withIndent(
        '  ',
      ).convert(entries.map((entry) => entry.toJson()).toList()),
    );
    if (!mounted) return;
    setState(() => recentVaults = entries);
  }

  Future<Directory> desktopRecoveryDirectory() async {
    final stateDirectory = await appStateDirectory();
    final directory = Directory(
      '${stateDirectory.path}${Platform.pathSeparator}Wallet APS Recovery',
    );
    if (!directory.existsSync()) directory.createSync(recursive: true);
    return directory;
  }

  String desktopRecoveryPrefix(String path) =>
      '${stableWalletPathKey(normalizedFileIdentity(path))}_';

  Future<File?> latestDesktopRecovery(String path) async {
    if (!isDesktopFilePlatform) return null;
    final directory = await desktopRecoveryDirectory();
    final prefix = desktopRecoveryPrefix(path);
    final candidates = directory
        .listSync(followLinks: false)
        .whereType<File>()
        .where(
          (file) =>
              file.uri.pathSegments.last.startsWith(prefix) &&
              file.path.toLowerCase().endsWith('.swl') &&
              SpbWalletDatabase.isStructurallyValid(file.path),
        )
        .toList()
      ..sort((a, b) => b.lastModifiedSync().compareTo(a.lastModifiedSync()));
    return candidates.firstOrNull;
  }

  Future<void> createDesktopRecoveryCopy() async {
    if (!isDesktopFilePlatform) return;
    final wallet = spbWallet;
    final path = spbWalletPath;
    if (wallet == null || path == null || path.isEmpty) return;
    final directory = await desktopRecoveryDirectory();
    final prefix = desktopRecoveryPrefix(path);
    final safeName = safeFileComponent(File(path).uri.pathSegments.last);
    final temporary = File(
      '${directory.path}${Platform.pathSeparator}'
      '.$prefix${DateTime.now().microsecondsSinceEpoch}-$safeName.tmp',
    );
    final recovery = File(
      '${directory.path}${Platform.pathSeparator}'
      '$prefix${DateTime.now().microsecondsSinceEpoch}-$safeName.swl',
    );
    try {
      await wallet.backupTo(temporary.path);
      if (!SpbWalletDatabase.isStructurallyValid(temporary.path)) {
        throw StateError('Резервная копия базы не прошла проверку.');
      }
      await temporary.rename(recovery.path);
      final copies = directory
          .listSync(followLinks: false)
          .whereType<File>()
          .where(
            (file) =>
                file.uri.pathSegments.last.startsWith(prefix) &&
                file.path.toLowerCase().endsWith('.swl'),
          )
          .toList()
        ..sort(
          (a, b) => b.lastModifiedSync().compareTo(a.lastModifiedSync()),
        );
      for (final old in copies.skip(5)) {
        try {
          old.deleteSync();
        } on FileSystemException {
          // A valid recent recovery already exists, so stale-copy cleanup is
          // best effort only.
        }
      }
    } finally {
      try {
        if (temporary.existsSync()) await temporary.delete();
      } on FileSystemException {
        // A completed recovery copy is already available.
      }
    }
  }

  Future<({SpbWalletDatabase wallet, bool recovered})>
      openDesktopWalletWithRecovery(String path, String password) async {
    final target = File(path);
    await recoverInterruptedAtomicReplace(target);
    Object? originalError;
    StackTrace? originalStackTrace;
    if (target.existsSync() && target.lengthSync() > 0) {
      try {
        return (
          wallet: SpbWalletDatabase.open(path, password),
          recovered: false,
        );
      } catch (error, stackTrace) {
        originalError = error;
        originalStackTrace = stackTrace;
        if (SpbWalletDatabase.isStructurallyValid(path)) {
          Error.throwWithStackTrace(error, stackTrace);
        }
      }
    }

    final recovery = await latestDesktopRecovery(path);
    if (recovery == null) {
      if (originalError != null && originalStackTrace != null) {
        Error.throwWithStackTrace(originalError, originalStackTrace);
      }
      return (wallet: SpbWalletDatabase.open(path, password), recovered: false);
    }

    final verification = SpbWalletDatabase.open(recovery.path, password);
    try {
      verification.loadSnapshot();
    } finally {
      verification.close(flush: false);
    }

    if (target.existsSync() && target.lengthSync() > 0) {
      final directory = await desktopRecoveryDirectory();
      final damaged = File(
        '${directory.path}${Platform.pathSeparator}'
        'damaged-${desktopRecoveryPrefix(path)}'
        '${DateTime.now().microsecondsSinceEpoch}.swl',
      );
      await target.copy(damaged.path);
      await flushFile(damaged);
    }
    await copyFileAtomically(recovery, target);
    return (wallet: SpbWalletDatabase.open(path, password), recovered: true);
  }

  Future<void> createSwlVault(
    String password, {
    String passwordHint = '',
    File? targetFile,
    bool rememberLocalFile = true,
    bool unlockAfterCreate = true,
  }) async {
    if (spbWallet != null) {
      final saved = await finalizeSessionTrash();
      if (!saved) {
        throw StateError(
          'Текущая база не закрыта: сначала устраните ошибку сохранения.',
        );
      }
    }
    final file = targetFile ?? await swlVaultFile();
    if (file.existsSync()) {
      throw StateError(
        'База "${file.uri.pathSegments.last}" уже есть. Выберите другое название или откройте существующую базу.',
      );
    }
    if (!file.parent.existsSync()) file.parent.createSync(recursive: true);
    final creatingFile = siblingOperationFile(file, 'walletaps-creating');
    final baseData = await rootBundle.load('assets/base_wallet/MyWallet.swl');
    final payload = <String, dynamic>{
      'path': creatingFile.path,
      'password': password,
      'passwordHint': passwordHint,
      'baseBytes': baseData.buffer.asUint8List(
        baseData.offsetInBytes,
        baseData.lengthInBytes,
      ),
    };
    try {
      await compute<Map<String, dynamic>, bool>(
        createSwlVaultFromBaseFile,
        payload,
      );
      final layout = await loadTemplateLayoutForNewVaults();
      if (layout != null) {
        final created = SpbWalletDatabase.open(creatingFile.path, password);
        try {
          created.applyTemplateLayout(layout);
        } finally {
          created.close();
        }
      }
      if (!SpbWalletDatabase.isStructurallyValid(creatingFile.path)) {
        throw StateError('Созданный файл базы не прошёл проверку SQLite.');
      }
      if (file.existsSync()) {
        throw StateError('Целевой файл появился во время создания базы.');
      }
      await creatingFile.rename(file.path);
    } finally {
      try {
        if (creatingFile.existsSync()) await creatingFile.delete();
      } on FileSystemException {
        // The final file was either not created or was already committed.
      }
    }

    spbIconIdByUiIcon.clear();
    await loadSpb64PngIconAssets();
    final wallet = SpbWalletDatabase.open(file.path, password);
    final snapshot = wallet.loadSnapshot();
    clearSessionUndoHistory();
    spbWallet?.close(flush: vaultDirty);
    spbWallet = wallet;
    if (isDesktopFilePlatform) activeDesktopVaultPath = file.path;
    vaultDirty = false;
    setState(() {
      spbWalletPath = file.path;
      spbWalletUri = null;
      spbRecoveredWorkingCopy = false;
      spbWritePending = false;
      spbWalletDisplayPath = file.path;
      applySpbSnapshot(snapshot);
      selectedItemId = items.isEmpty ? null : items.first.id;
      if (unlockAfterCreate) {
        unlocked = true;
        lastUserActivityAt = DateTime.now();
      }
      message = null;
    });
    if (rememberLocalFile) {
      await rememberRecentVault(file.path);
    }
  }

  Future<void> createNewVaultFromLogin() async {
    final pathController = TextEditingController();
    if (usesDocumentProviderVaults) {
      pathController.text = documentProviderStorageLabel;
    }
    final nameController = TextEditingController(text: 'Новая база');
    final newPasswordController = TextEditingController();
    final repeatPasswordController = TextEditingController();
    final hintController = TextEditingController();
    var showNewPassword = false;
    var showRepeatedPassword = false;
    var isCreating = false;
    var createdVault = false;
    Map<String, Object?>? androidDocument;
    String? dialogError;

    Future<void> pickNewVaultDirectory(StateSetter setDialogState) async {
      if (usesDocumentProviderVaults) {
        final baseName = nameController.text.trim().replaceAll(
              RegExp(r'\.swl$', caseSensitive: false),
              '',
            );
        final document = await spbWalletChannel
            .invokeMapMethod<String, Object?>('createSpbWalletDocument', {
          'displayName': '${baseName.isEmpty ? 'Новая база' : baseName}.swl',
        });
        if (document == null) return;
        setDialogState(() {
          androidDocument = document;
          pathController.text = document['displayPath']?.toString() ??
              document['displayName']?.toString() ??
              documentProviderStorageLabel;
          dialogError = null;
        });
        return;
      }
      var selectedDirectory = await FilePicker.platform.getDirectoryPath(
        dialogTitle: 'Назначить путь для новой базы',
        lockParentWindow: true,
      );
      if (selectedDirectory == null || selectedDirectory.trim().isEmpty) {
        return;
      }
      if (Platform.isLinux) {
        var entityType = await FileSystemEntity.type(
          selectedDirectory,
          followLinks: true,
        );
        if (entityType == FileSystemEntityType.notFound &&
            await File(selectedDirectory).parent.exists()) {
          entityType = FileSystemEntityType.file;
        }
        selectedDirectory = normalizeNewVaultDirectorySelection(
          selectedDirectory,
          entityType,
        );
        if (selectedDirectory == null) {
          setDialogState(
            () => dialogError = 'Выберите существующую папку для новой базы.',
          );
          return;
        }
      }
      setDialogState(() {
        pathController.text = selectedDirectory!;
        dialogError = null;
      });
    }

    final route = DialogRoute<void>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          backgroundColor: skinDialogBackground(context),
          surfaceTintColor: Colors.transparent,
          shape: skinAlertShape(context, 4),
          titlePadding: const EdgeInsets.fromLTRB(24, 16, 24, 4),
          title: GestureDetector(
            key: const Key('newVaultDialogDragHandle'),
            behavior: HitTestBehavior.opaque,
            onPanStart: (_) {
              unawaited(startLoginWindowDrag());
            },
            child: const SizedBox(
              height: 38,
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text('Создание новой базы'),
              ),
            ),
          ),
          content: Theme(
            data: Theme.of(context).copyWith(
              inputDecorationTheme: WalletSkinTokens.of(context).isRetro
                  ? const InputDecorationTheme(
                      filled: true,
                      fillColor: Colors.white,
                    )
                  : Theme.of(context).inputDecorationTheme,
            ),
            child: SizedBox(
              width: 420,
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    SizedBox(
                      height: 42,
                      child: TextField(
                        key: const Key('newVaultPath'),
                        controller: pathController,
                        readOnly: true,
                        autofocus: true,
                        onTap: () => pickNewVaultDirectory(setDialogState),
                        decoration: InputDecoration(
                          labelText: 'Назначить путь',
                          hintText: 'Назначить путь',
                          border: const OutlineInputBorder(),
                          isDense: true,
                          contentPadding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 8,
                          ),
                          suffixIconConstraints: const BoxConstraints.tightFor(
                            width: 40,
                            height: 40,
                          ),
                          suffixIcon: IconButton(
                            key: const Key('browseNewVaultPath'),
                            tooltip: usesDocumentProviderVaults
                                ? 'Выбрать файл в проводнике'
                                : 'Выбрать папку в проводнике',
                            padding: EdgeInsets.zero,
                            icon: const Icon(Icons.folder_open_outlined),
                            onPressed: () =>
                                pickNewVaultDirectory(setDialogState),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(height: 8),
                    SizedBox(
                      height: 42,
                      child: TextField(
                        key: const Key('newVaultName'),
                        controller: nameController,
                        decoration: const InputDecoration(
                          labelText: 'Название базы',
                          border: OutlineInputBorder(),
                          isDense: true,
                          contentPadding: EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 8,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(height: 8),
                    PasswordField(
                      key: const Key('newVaultPassword'),
                      onTap: () => editNewPassword(newPasswordController,
                          'Новый пароль', () => setDialogState(() {})),
                      controller: newPasswordController,
                      label: 'Новый пароль',
                      visible: showNewPassword,
                      onToggle: () => setDialogState(
                        () => showNewPassword = !showNewPassword,
                      ),
                      onChanged: (_) => setDialogState(() {}),
                      compact: true,
                      allowCopy: true,
                    ),
                    const SizedBox(height: 8),
                    PasswordStrengthBar(
                      key: const Key('newVaultPasswordStrength'),
                      password: newPasswordController.text,
                    ),
                    const SizedBox(height: 8),
                    PasswordField(
                      key: const Key('newVaultPasswordRepeat'),
                      onTap: () => editNewPassword(
                          repeatPasswordController,
                          'Повторите новый пароль',
                          () => setDialogState(() {})),
                      controller: repeatPasswordController,
                      label: 'Повторите новый пароль',
                      visible: showRepeatedPassword,
                      onToggle: () => setDialogState(
                        () => showRepeatedPassword = !showRepeatedPassword,
                      ),
                      compact: true,
                      allowCopy: true,
                    ),
                    const SizedBox(height: 8),
                    SizedBox(
                      height: 42,
                      child: TextField(
                        key: const Key('newVaultPasswordHint'),
                        controller: hintController,
                        decoration: const InputDecoration(
                          labelText: 'Подсказка',
                          border: OutlineInputBorder(),
                          isDense: true,
                          contentPadding: EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 8,
                          ),
                        ),
                      ),
                    ),
                    if (dialogError != null) ...[
                      const SizedBox(height: 12),
                      Text(
                        dialogError!,
                        key: const Key('newVaultError'),
                        style: TextStyle(
                          color: Theme.of(context).colorScheme.error,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
          actionsPadding: const EdgeInsets.fromLTRB(24, 8, 24, 20),
          actions: [
            SizedBox(
              width: double.infinity,
              child: Row(children: [
                SpbGradientActionButton(
                  key: const Key('generateNewVaultPassword'),
                  icon: Icons.password,
                  tooltip: 'Генератор паролей',
                  hoverHighlight: true,
                  colors: const [Color(0xff333333), Color(0xff000000)],
                  onTap: isCreating
                      ? null
                      : () {
                          final password = generateVaultPassword();
                          setDialogState(() {
                            newPasswordController.text = password;
                            repeatPasswordController.text = password;
                            dialogError = null;
                          });
                        },
                ),
                const Spacer(),
                SizedBox.square(
                  dimension: 48,
                  child: IgnorePointer(
                    ignoring: isCreating,
                    child: Opacity(
                      opacity: isCreating ? 0.6 : 1,
                      child: SpbGradientActionButton(
                        key: const Key('cancelCreateVault'),
                        icon: Icons.close,
                        tooltip: 'Отмена',
                        colors: const [Color(0xffd32b31), Color(0xff7f0609)],
                        onTap: () => Navigator.of(dialogContext).pop(),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                SizedBox.square(
                  dimension: 48,
                  child: IgnorePointer(
                    ignoring: isCreating,
                    child: Opacity(
                      opacity: isCreating ? 0.6 : 1,
                      child: SpbGradientActionButton(
                        key: const Key('confirmCreateVault'),
                        icon: Icons.check,
                        tooltip: 'Создать базу',
                        colors: const [Color(0xff43a047), Color(0xff1b5e20)],
                        onTap: () async {
                          final selectedDirectory = pathController.text.trim();
                          final name = nameController.text.trim().replaceAll(
                                RegExp(r'\.swl$', caseSensitive: false),
                                '',
                              );
                          final newPassword = newPasswordController.text;
                          if (!usesDocumentProviderVaults &&
                              selectedDirectory.isEmpty) {
                            setDialogState(
                              () => dialogError =
                                  'Назначьте путь для файла новой базы.',
                            );
                            return;
                          }
                          if (name.isEmpty) {
                            setDialogState(
                              () => dialogError = 'Введите название базы.',
                            );
                            return;
                          }
                          if (newPassword.isEmpty) {
                            setDialogState(
                              () => dialogError = 'Введите новый пароль.',
                            );
                            return;
                          }
                          if (newPassword != repeatPasswordController.text) {
                            setDialogState(
                              () => dialogError = 'Новые пароли не совпадают.',
                            );
                            return;
                          }

                          final previousName = vaultNameController.text;
                          setDialogState(() {
                            isCreating = true;
                            dialogError = null;
                          });
                          vaultNameController.text = name;
                          try {
                            if (usesDocumentProviderVaults) {
                              final document = androidDocument ??
                                  await spbWalletChannel
                                      .invokeMapMethod<String, Object?>(
                                    'createSpbWalletDocument',
                                    {
                                      'displayName':
                                          '$normalizedVaultBaseName.swl',
                                    },
                                  );
                              if (document == null) {
                                if (dialogContext.mounted) {
                                  setDialogState(() => isCreating = false);
                                }
                                return;
                              }
                              final directory = await appVaultDirectory();
                              final targetFile = File(
                                '${directory.path}${Platform.pathSeparator}'
                                '${DateTime.now().microsecondsSinceEpoch}_'
                                '$normalizedVaultBaseName.swl',
                              );
                              await createSwlVault(
                                newPassword,
                                passwordHint: hintController.text,
                                targetFile: targetFile,
                                rememberLocalFile: false,
                                unlockAfterCreate: false,
                              );
                              spbWalletUri = document['uri']?.toString();
                              spbWalletDisplayPath =
                                  document['displayPath']?.toString() ??
                                      document['displayName']?.toString();
                              spbWalletWritable = document['writable'] != false;
                              final written =
                                  await writeBackSpbWallet(force: true);
                              if (!written) {
                                throw StateError(
                                  'Не удалось записать новую базу в выбранный файл.',
                                );
                              }
                              await rememberRecentVaultEntry(
                                ExistingVault(
                                  title: document['displayName']?.toString() ??
                                      '$normalizedVaultBaseName.swl',
                                  uri: spbWalletUri,
                                  displayPath: spbWalletDisplayPath,
                                ),
                              );
                            } else {
                              final targetFile = File(
                                '${Directory(selectedDirectory).path}'
                                '${Platform.pathSeparator}'
                                '$normalizedVaultBaseName.swl',
                              );
                              await createSwlVault(
                                newPassword,
                                passwordHint: hintController.text,
                                targetFile: targetFile,
                                unlockAfterCreate: false,
                              );
                            }
                            entryMode = EntryMode.openSwl;
                            createdVault = true;
                            if (dialogContext.mounted) {
                              Navigator.of(dialogContext).pop();
                            }
                          } catch (error) {
                            vaultNameController.text = previousName;
                            if (dialogContext.mounted) {
                              setDialogState(() {
                                isCreating = false;
                                dialogError = 'Не удалось создать базу: $error';
                              });
                            }
                          }
                        },
                      ),
                    ),
                  ),
                ),
              ]),
            ),
          ],
        ),
      ),
    );
    await Navigator.of(context, rootNavigator: true).push(route);
    // Fields can rebuild during the route's exit animation (e.g. focus/IME
    // changes after Copy). Release their controllers after overlay removal.
    await route.completed;

    pathController.dispose();
    nameController.dispose();
    newPasswordController.clear();
    repeatPasswordController.clear();
    hintController.clear();
    newPasswordController.dispose();
    repeatPasswordController.dispose();
    hintController.dispose();
    if (!mounted) return;
    if (createdVault) {
      passwordController.clear();
      confirmController.clear();
      setState(() {
        unlocked = true;
        lastUserActivityAt = DateTime.now();
        message = null;
      });
    } else if (!unlocked) {
      passwordFocusNode.requestFocus();
    }
  }

  Future<void> replaceCurrentWalletPassword({
    required String oldPassword,
    required String newPassword,
    required String passwordHint,
  }) async {
    final wallet = spbWallet;
    final path = spbWalletPath;
    if (wallet == null || path == null || path.isEmpty) {
      throw StateError('База не открыта.');
    }
    wallet.saveRecentlyOpenedCardIds(recentlyOpenedItemIds);
    wallet.flushToDisk();
    final sourceFile = File(path);
    final suffix = DateTime.now().microsecondsSinceEpoch;
    final temporaryFile = File('$path.password-change-$suffix.tmp');
    final backupFile = siblingOperationFile(sourceFile, 'walletaps-backup');
    final sourceSnapshot = await createTemporaryWalletSnapshot(
      wallet,
      'password-source',
    );
    try {
      await compute<Map<String, dynamic>, bool>(
        cloneSwlVaultWithPassword,
        <String, dynamic>{
          'path': temporaryFile.path,
          'password': newPassword,
          'sourcePassword': oldPassword,
          'passwordHint': passwordHint,
          'baseBytes': await sourceSnapshot.readAsBytes(),
        },
      );
    } finally {
      try {
        if (sourceSnapshot.existsSync()) await sourceSnapshot.delete();
      } on FileSystemException {
        // The validated temporary clone is already independent of the source.
      }
    }
    final verification = SpbWalletDatabase.open(
      temporaryFile.path,
      newPassword,
    );
    verification.close(flush: false);

    clearSessionUndoHistory();
    wallet.close(flush: false);
    spbWallet = null;
    try {
      await sourceFile.rename(backupFile.path);
      await temporaryFile.rename(sourceFile.path);
      final reopened = SpbWalletDatabase.open(path, newPassword);
      final snapshot = reopened.loadSnapshot();
      spbWallet = reopened;
      vaultDirty = false;
      // Keep the widget tree stable while the password dialog is still on
      // screen. The caller rebuilds the vault after the dialog route has
      // finished removing its inherited widgets and tooltip overlays.
      applySpbSnapshot(snapshot);
      final written = await writeBackSpbWallet(force: true);
      if (!written) {
        throw StateError('Не удалось записать базу в исходное хранилище.');
      }
      try {
        if (backupFile.existsSync()) await backupFile.delete();
      } on FileSystemException {
        // The password change is complete; retaining the old backup is safe.
      }
    } catch (_) {
      spbWallet?.close(flush: false);
      spbWallet = null;
      File? failedReplacement;
      if (backupFile.existsSync()) {
        if (sourceFile.existsSync()) {
          failedReplacement = siblingOperationFile(
            sourceFile,
            'password-change-failed',
          );
          await sourceFile.rename(failedReplacement.path);
        }
        try {
          await backupFile.rename(sourceFile.path);
        } catch (_) {
          if (!sourceFile.existsSync() &&
              (failedReplacement?.existsSync() ?? false)) {
            await failedReplacement!.rename(sourceFile.path);
          }
          rethrow;
        }
        try {
          if (failedReplacement?.existsSync() ?? false) {
            await failedReplacement!.delete();
          }
        } on FileSystemException {
          // The original wallet has already been restored.
        }
      }
      spbWallet = SpbWalletDatabase.open(path, oldPassword);
      if (temporaryFile.existsSync()) await temporaryFile.delete();
      rethrow;
    }
  }

  Future<void> openChangePasswordDialog({
    @visibleForTesting
    Future<void> Function({
      required String oldPassword,
      required String newPassword,
      required String passwordHint,
    })? replacePassword,
  }) async {
    final oldController = TextEditingController();
    final newController = TextEditingController();
    final repeatController = TextEditingController();
    final hintController = TextEditingController(
      text: spbWallet?.loadPasswordHint() ?? '',
    );
    var showOld = false;
    var showNew = false;
    var showRepeat = false;
    var saving = false;
    String? errorText;
    final dialogRoute = DialogRoute<bool>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) {
          final media = MediaQuery.of(context);
          final narrow = media.size.width < 600;
          return AlertDialog(
            key: const Key('changePasswordDialog'),
            scrollable: true,
            insetPadding: EdgeInsets.symmetric(
              horizontal: narrow ? 4 : 40,
              vertical: narrow ? 8 : 24,
            ),
            backgroundColor: skinDialogBackground(context),
            surfaceTintColor: Colors.transparent,
            shape: skinAlertShape(context, 4),
            titlePadding: const EdgeInsets.fromLTRB(24, 16, 24, 4),
            title: GestureDetector(
              key: const Key('changePasswordDialogDragHandle'),
              behavior: HitTestBehavior.opaque,
              onPanStart: (_) {
                unawaited(startLoginWindowDrag());
              },
              child: const SizedBox(
                height: 38,
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Text('Изменить пароль'),
                ),
              ),
            ),
            content: SizedBox(
              width: narrow ? double.maxFinite : 420,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  PasswordField(
                    key: const Key('changePasswordOld'),
                    controller: oldController,
                    label: 'Старый пароль',
                    visible: showOld,
                    onToggle: () => setDialogState(() => showOld = !showOld),
                    compact: true,
                  ),
                  const SizedBox(height: 8),
                  PasswordField(
                    key: const Key('changePasswordNew'),
                    onTap: () => editNewPassword(newController, 'Новый пароль',
                        () => setDialogState(() {})),
                    controller: newController,
                    label: 'Новый пароль',
                    visible: showNew,
                    onChanged: (_) => setDialogState(() {}),
                    onToggle: () => setDialogState(() => showNew = !showNew),
                    compact: true,
                    allowCopy: true,
                  ),
                  const SizedBox(height: 8),
                  PasswordStrengthBar(
                    key: const Key('changePasswordStrength'),
                    password: newController.text,
                  ),
                  const SizedBox(height: 8),
                  PasswordField(
                    key: const Key('changePasswordRepeat'),
                    onTap: () => editNewPassword(repeatController,
                        'Повторите новый пароль', () => setDialogState(() {})),
                    controller: repeatController,
                    label: 'Повторите новый пароль',
                    visible: showRepeat,
                    onToggle: () =>
                        setDialogState(() => showRepeat = !showRepeat),
                    compact: true,
                    allowCopy: true,
                  ),
                  const SizedBox(height: 8),
                  SizedBox(
                    height: 42,
                    child: TextField(
                      key: const Key('changePasswordHint'),
                      controller: hintController,
                      decoration: InputDecoration(
                        labelText: 'Подсказка',
                        filled: true,
                        fillColor: WalletSkinTokens.of(context).isRetro
                            ? Colors.white
                            : WalletSkinTokens.of(context).surface,
                        border: const OutlineInputBorder(),
                        isDense: true,
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 8,
                        ),
                      ),
                    ),
                  ),
                  if (errorText != null) ...[
                    const SizedBox(height: 12),
                    Text(
                      errorText!,
                      key: const Key('changePasswordError'),
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.error,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            actionsPadding: const EdgeInsets.fromLTRB(24, 8, 24, 20),
            actions: [
              SizedBox(
                width: double.infinity,
                child: Row(children: [
                  SpbGradientActionButton(
                    key: const Key('generateChangedVaultPassword'),
                    icon: Icons.password,
                    tooltip: 'Генератор паролей',
                    hoverHighlight: true,
                    colors: const [Color(0xff333333), Color(0xff000000)],
                    onTap: saving
                        ? null
                        : () {
                            final password = generateVaultPassword();
                            setDialogState(() {
                              newController.text = password;
                              repeatController.text = password;
                              errorText = null;
                            });
                          },
                  ),
                  const Spacer(),
                  IgnorePointer(
                    ignoring: saving,
                    child: Opacity(
                      opacity: saving ? 0.6 : 1,
                      child: SpbGradientActionButton(
                        key: const Key('cancelChangePassword'),
                        icon: Icons.close,
                        tooltip: 'Отменить',
                        colors: const [Color(0xffff5a5f), Color(0xffa90000)],
                        onTap: () {
                          Tooltip.dismissAllToolTips();
                          Navigator.of(dialogContext).pop(false);
                        },
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  IgnorePointer(
                    ignoring: saving,
                    child: Opacity(
                      opacity: saving ? 0.6 : 1,
                      child: SpbGradientActionButton(
                        key: const Key('confirmChangePassword'),
                        icon: Icons.check,
                        tooltip: saving ? 'Сохранение…' : 'Сохранить',
                        colors: const [Color(0xff5bc96d), Color(0xff08772f)],
                        onTap: () async {
                          FocusScope.of(dialogContext).unfocus();
                          await SystemChannels.textInput.invokeMethod<void>(
                            'TextInput.hide',
                          );
                          await WidgetsBinding.instance.endOfFrame;
                          final oldPassword = oldController.text;
                          final newPassword = newController.text;
                          final repeatedPassword = repeatController.text;
                          if (oldPassword.isEmpty) {
                            setDialogState(
                              () => errorText = 'Введите старый пароль.',
                            );
                            return;
                          }
                          if (newPassword.isEmpty) {
                            setDialogState(
                                () => errorText = 'Введите новый пароль.');
                            return;
                          }
                          if (newPassword != repeatedPassword) {
                            setDialogState(
                              () => errorText = 'Новые пароли не совпадают.',
                            );
                            return;
                          }
                          setDialogState(() {
                            saving = true;
                            errorText = null;
                          });
                          try {
                            await (replacePassword ??
                                replaceCurrentWalletPassword)(
                              oldPassword: oldPassword,
                              newPassword: newPassword,
                              passwordHint: hintController.text,
                            );
                            if (dialogContext.mounted) {
                              Tooltip.dismissAllToolTips();
                              Navigator.of(dialogContext).pop(true);
                            }
                          } catch (error, stackTrace) {
                            debugPrint(
                                'Password change failed: $error\n$stackTrace');
                            if (dialogContext.mounted) {
                              setDialogState(() {
                                saving = false;
                                errorText =
                                    'Не удалось изменить пароль. Проверьте старый пароль.';
                              });
                            }
                          }
                        },
                      ),
                    ),
                  ),
                ]),
              ),
            ],
          );
        },
      ),
    );
    final passwordChanged = await Navigator.of(
      context,
      rootNavigator: true,
    ).push(dialogRoute);
    // Navigator.push completes when pop is requested. DialogRoute.completed
    // waits until the reverse transition has removed every overlay entry.
    await dialogRoute.completed;
    oldController.dispose();
    newController.dispose();
    repeatController.dispose();
    hintController.dispose();
    if (passwordChanged == true && mounted) {
      setState(() {});
      showSpbOperationMessage('Пароль базы изменён.');
    }
  }

  Future<void> chooseExistingVault(ExistingVault vault) async {
    try {
      if (usesPersistentVaultReferences && vault.uri != null) {
        final copied = await _loadVaultDocument(
          'copySpbWallet',
          {'uri': vault.uri, 'displayName': vault.title},
        );
        final localPath = copied?['localPath']?.toString();
        if (localPath == null || localPath.isEmpty) {
          throw StateError('Не удалось открыть выбранную базу.');
        }
        final closed = await closeCurrentVaultForPasswordPrompt();
        if (!closed || !mounted) return;
        setState(() {
          entryMode = EntryMode.openSwl;
          message = null;
          spbWalletPath = localPath;
          spbWalletUri = vault.uri;
          spbWalletWritable = copied?['writable'] != false;
          spbRecoveredWorkingCopy = copied?['recovered'] == true;
          spbWritePending = spbRecoveredWorkingCopy;
          spbWalletDisplayPath =
              copied?['displayPath']?.toString() ?? vault.displayPath;
          vaultNameController.text =
              copied?['displayName']?.toString() ?? vault.title;
        });
      } else {
        final closed = await closeCurrentVaultForPasswordPrompt();
        if (!closed || !mounted) return;
        setState(() {
          entryMode = EntryMode.openSwl;
          message = null;
          spbWalletPath = vault.path;
          spbWalletUri = null;
          spbWalletWritable = true;
          spbRecoveredWorkingCopy = false;
          spbWritePending = false;
          spbWalletDisplayPath = vault.displayPath ?? vault.path;
          vaultNameController.text = vault.title;
        });
      }
      if (shouldResumeAppleVaultUnlock(
        defaultTargetPlatform,
        vaultUri: vault.uri,
        password: passwordController.text,
      )) {
        // The user can finish typing while the native side is restoring the
        // security-scoped file reference. No text-change event follows that
        // restore, so explicitly resume the pending automatic unlock before
        // waiting for the recent-file list to be persisted.
        scheduleAutomaticUnlock();
      }
      await rememberRecentVaultEntry(
        ExistingVault(
          title: vaultNameController.text,
          path: usesPersistentVaultReferences && spbWalletUri != null
              ? null
              : spbWalletPath,
          uri: spbWalletUri,
          displayPath: spbWalletDisplayPath,
        ),
      );
      if (usesPersistentVaultReferences && spbRecoveredWorkingCopy) {
        showSpbOperationMessage(
          'Исходный файл пуст или повреждён. Открыта последняя внутренняя резервная копия.',
        );
      }
    } catch (error) {
      setState(
        () => message = 'Не удалось открыть последнюю базу: $error',
      );
    }
  }

  Future<bool> writeBackSpbWallet({bool force = false}) {
    if (force) _spbForceWriteQueued = true;
    final inFlight = _spbWriteInFlight;
    if (inFlight != null) return inFlight;

    final operation = _drainSpbWalletWrites();
    _spbWriteInFlight = operation;
    void clearInFlight() {
      if (identical(_spbWriteInFlight, operation)) {
        _spbWriteInFlight = null;
      }
    }

    unawaited(
      operation.then<void>(
        (_) => clearInFlight(),
        onError: (Object _, StackTrace __) => clearInFlight(),
      ),
    );
    return operation;
  }

  Future<bool> _drainSpbWalletWrites() async {
    while (true) {
      final forced = _spbForceWriteQueued;
      _spbForceWriteQueued = false;
      if (!forced && !vaultDirty && !spbWritePending) return true;

      spbWritePending = true;
      final generation = _vaultChangeGeneration;
      final written = await _writeBackSpbWalletOnce();
      if (!written) {
        spbWritePending = true;
        return false;
      }
      if (generation == _vaultChangeGeneration && !_spbForceWriteQueued) {
        vaultDirty = false;
        spbWritePending = false;
        return true;
      }
    }
  }

  Future<bool> _writeBackSpbWalletOnce() async {
    File? androidWriteSnapshot;
    try {
      spbWallet?.saveRecentlyOpenedCardIds(recentlyOpenedItemIds);
      spbWallet?.flushToDisk();
      if (usesPersistentVaultReferences &&
          spbWalletUri != null &&
          spbWalletPath != null) {
        if (!spbWalletWritable) {
          throw StateError(
            'Файл открыт только для чтения. Выберите доступный для записи файл.',
          );
        }
        final workingCopy = File(spbWalletPath!);
        if (!FileSystemEntity.isFileSync(workingCopy.path) ||
            workingCopy.lengthSync() == 0) {
          throw StateError(
            'Рабочая копия базы отсутствует или пуста; исходный файл не изменён.',
          );
        }
        androidWriteSnapshot = File(
          '${Directory.systemTemp.path}${Platform.pathSeparator}'
          'spbwallet_write_${DateTime.now().microsecondsSinceEpoch}.swl',
        );
        await spbWallet!.backupTo(androidWriteSnapshot.path);
        if (androidWriteSnapshot.lengthSync() == 0) {
          throw StateError('Не удалось создать снимок базы для записи.');
        }
        final written = await spbWalletChannel.invokeMethod<bool>(
          'writeSpbWallet',
          {'uri': spbWalletUri, 'localPath': androidWriteSnapshot.path},
        );
        if (written != true) {
          throw StateError('Система не подтвердила запись файла.');
        }
      } else if (isDesktopFilePlatform) {
        await createDesktopRecoveryCopy();
      }
      return true;
    } catch (error) {
      if (mounted) {
        final failure =
            'Изменения сохранены в рабочей копии, но не записаны в исходную '
            'базу: $error';
        setState(() => message = failure);
        showWorkingCopySaveError(failure);
      }
      return false;
    } finally {
      try {
        if (androidWriteSnapshot?.existsSync() ?? false) {
          androidWriteSnapshot!.deleteSync();
        }
      } on FileSystemException {
        // The system cache directory will eventually discard stale snapshots.
      }
    }
  }

  bool ensureSpbWalletWritable() {
    if (!usesPersistentVaultReferences ||
        spbWalletUri == null ||
        spbWalletWritable) {
      return true;
    }
    showSpbOperationMessage(
      'Эта база открыта только для чтения. Изменения не выполнялись.',
    );
    return false;
  }

  Future<void> createDatedArchiveCopy() async {
    if (spbWallet == null || spbWalletPath == null) {
      setState(() => message = 'Сначала откройте базу.');
      return;
    }
    final saved = await writeBackSpbWallet();
    if (!saved || !mounted) return;
    if (usesDocumentProviderVaults) {
      File? snapshotFile;
      try {
        final now = DateTime.now();
        String two(int value) => value.toString().padLeft(2, '0');
        final baseName = selectedVaultTitle.replaceAll(
          RegExp(r'[\\/:*?"<>|]'),
          '_',
        );
        snapshotFile = await createTemporaryWalletSnapshot(
          spbWallet!,
          'archive',
        );
        final bytes = await snapshotFile.readAsBytes();
        final path = await FilePicker.platform.saveFile(
          dialogTitle: 'Сохранить архивную копию',
          fileName: '${baseName}_${now.year}${two(now.month)}'
              '${two(now.day)}_${two(now.hour)}${two(now.minute)}.swl',
          type: FileType.custom,
          allowedExtensions: const ['swl'],
          bytes: bytes,
        );
        if (path != null) {
          showSpbOperationMessage('Архивная копия сохранена.');
        }
      } catch (error) {
        showSpbOperationMessage('Не удалось сохранить архивную копию: $error');
      } finally {
        try {
          if (snapshotFile?.existsSync() ?? false) {
            await snapshotFile!.delete();
          }
        } on FileSystemException {
          // Android eventually clears stale cache snapshots.
        }
      }
      return;
    }
    final sourcePath = spbWalletPath!;
    final source = File(sourcePath);
    if (!source.existsSync()) {
      setState(() => message = 'Исходный файл базы не найден: $sourcePath');
      return;
    }
    final now = DateTime.now();
    String two(int value) => value.toString().padLeft(2, '0');
    final suffix = '${now.year}${two(now.month)}${two(now.day)}';
    final sourceName = source.uri.pathSegments.last;
    final baseName = sourceName.replaceFirst(
      RegExp(r'\.swl$', caseSensitive: false),
      '',
    );
    final archiveName = '${suffix}_arc_$baseName.swl';
    final archivePath =
        '${source.parent.path}${Platform.pathSeparator}$archiveName';
    try {
      await backupWalletAtomically(spbWallet!, File(archivePath));
      if (!mounted) return;
      setState(() => message = 'Архивная копия создана: $archivePath');
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(content: Text('Архивная копия создана: $archiveName')),
        );
    } catch (error) {
      if (!mounted) return;
      setState(() => message = 'Не удалось создать архивную копию: $error');
    }
  }

  Future<void> repairCurrentWalletCompatibility() async {
    final wallet = spbWallet;
    final path = spbWalletPath;
    if (wallet == null || path == null || !ensureSpbWalletWritable()) return;
    final source = File(path);
    if (!source.existsSync()) {
      showSpbOperationMessage('Рабочая копия базы не найдена.');
      return;
    }
    final stamp = DateTime.now().toUtc().toIso8601String().replaceAll(':', '-');
    final backup = File('$path.compatibility-$stamp.backup.swl');
    SpbWalletUndoSnapshot? undo;
    try {
      wallet.flushToDisk();
      await wallet.backupTo(backup.path);
      undo = await wallet.createUndoSnapshot();
      final report = wallet.repairLegacyCompatibility();
      markVaultDirty();
      final written = await writeBackSpbWallet(force: true);
      if (!written) {
        throw StateError('Исправленная база не записана в исходный файл.');
      }
      undo.dispose();
      undo = null;
      final snapshot = wallet.loadSnapshot();
      if (!mounted) return;
      setState(() {
        applySpbSnapshot(snapshot);
        message = '${report.userMessage} Резервная копия: ${backup.path}';
      });
      showSpbOperationMessage(report.userMessage);
    } catch (error) {
      if (undo != null) {
        await wallet.restoreUndoSnapshot(undo);
        undo.dispose();
      }
      showSpbOperationMessage(
        'Восстановление отменено, исходные данные сохранены: $error',
      );
    }
  }

  List<CardTemplate> spbTemplatesToUi(List<SpbWalletTemplateRecord> source) {
    return source.map((template) {
      final fields = template.fields.map((field) {
        final type = spbFieldTypeToUi(field.fieldTypeId, field.name);
        final secret = spbFieldIsSecret(field.fieldTypeId, field.name);
        return FieldDefinition(
          id: field.id,
          label: field.name.isEmpty ? 'Поле' : field.name,
          type: type,
          secret: secret,
        );
      }).toList();
      if (!fields.any((field) => field.id == spbDescriptionFieldId)) {
        fields.add(
          const FieldDefinition(
            id: spbDescriptionFieldId,
            label: 'Заметки',
            type: 'multiline_note',
          ),
        );
      }
      final iconId = spbTemplateIconForUi(template);
      rememberSpbIcon(iconId, template.iconId);
      return CardTemplate(
        id: template.id,
        name: template.name,
        iconId: iconId,
        colorId: spbTemplateColorToPaletteId(template.cardColor),
        spbColor: template.cardColor,
        categoryPath: template.categoryPath,
        fields: fields,
      );
    }).toList();
  }

  void applySpbSnapshot(SpbWalletSnapshot snapshot) {
    templateFolderSettings = spbWallet?.loadTemplateFolders() ?? [];
    cardLoadFailures = List.of(snapshot.cardLoadFailures);
    walletLoadReport = snapshot.loadReport.hasIssues
        ? snapshot.loadReport
        : WalletLoadReport([
            for (final failure in cardLoadFailures)
              WalletLoadIssue(
                kind: WalletLoadIssueKind.card,
                entityId: failure.cardId,
                reason: failure.reason,
              ),
          ]);
    if (walletLoadReport.hasIssues) {
      message = walletLoadReport.issues.length == cardLoadFailures.length
          ? 'Не удалось отобразить ${cardLoadFailures.length} карточек'
          : 'Не удалось загрузить ${walletLoadReport.issues.length} элементов';
    }
    spbEmbeddedIconPngs = Map<String, Uint8List>.from(
      snapshot.embeddedIconPngs,
    );
    final loadedTemplates = spbTemplatesToUi(snapshot.templates);
    final knownTemplateIds =
        loadedTemplates.map((template) => template.id).toSet();
    final missingTemplateIds = snapshot.cards
        .map((card) => card.templateId)
        .where((id) => !knownTemplateIds.contains(id))
        .toSet();
    for (final templateId in missingTemplateIds) {
      final fieldIds = snapshot.cards
          .where((card) => card.templateId == templateId)
          .expand((card) => card.fieldValues.keys)
          .toSet()
          .toList()
        ..sort();
      loadedTemplates.add(
        CardTemplate(
          id: templateId,
          name: 'Неизвестный шаблон',
          iconId: 'key',
          colorId: 'neutral',
          fields: [
            for (var index = 0; index < fieldIds.length; index++)
              FieldDefinition(
                id: fieldIds[index],
                label: 'Сохранённое поле ${index + 1}',
                type: 'text',
              ),
            const FieldDefinition(
              id: spbDescriptionFieldId,
              label: 'Заметки',
              type: 'multiline_note',
            ),
          ],
        ),
      );
    }
    loadedTemplates.sort(
      (a, b) => compareNamedEntities(a.name, a.id, b.name, b.id),
    );
    templates = loadedTemplates;
    templatesById = indexEntitiesById(templates, (template) => template.id);
    items = spbCardsToUi(snapshot.cards)
        .where(
          (item) =>
              !sessionTrashCardIds.contains(item.id) &&
              !sessionTrashTemplateIds.contains(item.templateId) &&
              !isPathInSessionTrash(item.category),
        )
        .toList();
    templates = loadedTemplates
        .where((template) => !sessionTrashTemplateIds.contains(template.id))
        .toList();
    templatesById = indexEntitiesById(templates, (template) => template.id);
    itemsById = indexEntitiesById(items, (item) => item.id);
    final folderNames = spbTemplateFolderNames.toSet();
    if (!folderNames.contains(selectedTemplateFolder)) {
      selectedTemplateFolder = null;
    }
    expandedTemplateFolders.removeWhere((name) => !folderNames.contains(name));
    selectedItemIds.removeWhere((id) => !itemsById.containsKey(id));
    selectedTemplateIds.removeWhere((id) => !templatesById.containsKey(id));
    categoryIconsByPath = spbCategoryIconsToUi(snapshot.categories)
      ..removeWhere((path, _) => isPathInSessionTrash(path));
    categoryColorsByPath = spbCategoryColorsToUi(snapshot.categories)
      ..removeWhere((path, _) => isPathInSessionTrash(path));
    categoryIdsByPath = spbCategoryIdsToUi(snapshot.categories)
      ..removeWhere((path, _) => isPathInSessionTrash(path));
    categoryPathsById = {
      for (final entry in categoryIdsByPath.entries) entry.value: entry.key,
    };
    if (selectedCategoryId != null) {
      selectedCategoryPath = categoryPathsById[selectedCategoryId] ?? '';
      if (selectedCategoryPath.isEmpty) selectedCategoryId = null;
    } else if (selectedCategoryPath.isNotEmpty) {
      selectedCategoryId = categoryIdsByPath[selectedCategoryPath];
    }
    categoryPaths = spbCategoryPathsToUi(snapshot.categories)
      ..removeWhere(isPathInSessionTrash);
    final validIds = items.map((item) => item.id).toSet();
    recentlyOpenedItemIds
      ..clear()
      ..addAll(
        (spbWallet?.loadRecentlyOpenedCardIds() ?? const <String>[])
            .where(validIds.contains)
            .take(10),
      );
  }

  List<SecretItem> spbCardsToUi(List<SpbWalletCardRecord> source) {
    return source.map((card) {
      final template = templateFor(card.templateId);
      final iconId = spbCardIconForUi(card.iconId, template.iconId);
      final values = spbCardValuesForUi(template, card);
      rememberSpbIcon(iconId, card.iconId);
      return SecretItem(
        id: card.id,
        templateId: card.templateId,
        title: card.title.isEmpty ? 'Карточка базы' : card.title,
        category: card.categoryPath,
        colorId: spbColorToPaletteId(card.cardColor),
        iconId: iconId,
        values: values,
        attachments: card.attachments
            .map(
              (attachment) => SecretAttachment(
                id: attachment.id,
                fileName: attachment.fileName,
                size: attachment.size,
                decodeError: attachment.decodeError,
              ),
            )
            .toList(),
        modifiedAt: card.modifiedAt ??
            DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
        hitCount: card.hitCount,
        backgroundImageBase64: card.backgroundImageBase64,
        spbColor: card.cardColor,
        fieldOrder: card.fieldOrder,
        hiddenFieldIds: card.hiddenFieldIds,
        customFields: card.customFields.map(FieldDefinition.fromJson).toList(),
      );
    }).toList();
  }

  void rememberSpbIcon(String uiIconId, String spbIconId) {
    if (spbIconId.isEmpty || !isSpbHexId(spbIconId)) return;
    spbIconIdByUiIcon.putIfAbsent(uiIconId, () => spbIconId);
  }

  String? spbIconIdForUi(String uiIconId, String fallbackUiIconId) {
    if (isSpbHexId(uiIconId)) return uiIconId.toUpperCase();
    final selectedAsset = spbPngIconAsset(uiIconId);
    if (selectedAsset != null) {
      final normalizedSelectedAsset = normalizeSpbPackedIconId(selectedAsset);
      for (final entry in spbOriginalIconAssets.entries) {
        if (normalizeSpbPackedIconId(entry.value) == normalizedSelectedAsset) {
          return entry.key;
        }
      }
    }
    final direct = spbIconIdByUiIcon[uiIconId];
    if (direct != null && isSpbHexId(direct)) return direct;
    if (uiIconId == fallbackUiIconId) {
      final fallback = spbIconIdByUiIcon[fallbackUiIconId];
      if (fallback != null && isSpbHexId(fallback)) return fallback;
    }
    return syntheticSpbIconIdForUi(uiIconId);
  }

  Map<String, String> spbCategoryIconsToUi(
    List<SpbWalletCategoryRecord> categories,
  ) {
    final byId = {for (final category in categories) category.id: category};
    final result = <String, String>{};
    String pathFor(SpbWalletCategoryRecord category) {
      final names = <String>[];
      var current = category;
      var guard = 0;
      while (guard++ < 64) {
        if (current.name.isNotEmpty) names.add(current.name);
        final parent = byId[current.parentId];
        if (parent == null) break;
        current = parent;
      }
      return names.reversed.join(' / ');
    }

    for (final category in categories) {
      final path = pathFor(category);
      if (path.isEmpty) continue;
      final iconId = spbFolderIconAsset(path, category.iconId);
      rememberSpbIcon(iconId, category.iconId);
      result[path] = iconId;
    }
    return result;
  }

  Map<String, String> spbCategoryColorsToUi(
    List<SpbWalletCategoryRecord> categories,
  ) {
    final byId = {for (final category in categories) category.id: category};
    final result = <String, String>{};
    for (final category in categories) {
      if (category.colorId.isEmpty) continue;
      final names = <String>[];
      var current = category;
      var guard = 0;
      while (guard++ < 64) {
        if (current.name.isNotEmpty) names.add(current.name);
        final parent = byId[current.parentId];
        if (parent == null) break;
        current = parent;
      }
      final path = names.reversed.join(' / ');
      if (path.isNotEmpty) result[path] = category.colorId;
    }
    return result;
  }

  Map<String, String> spbCategoryIdsToUi(
    List<SpbWalletCategoryRecord> categories,
  ) {
    final pathsById = buildCategoryPathsById(
      categories,
      idOf: (category) => category.id,
      parentIdOf: (category) => category.parentId,
      nameOf: (category) => category.name,
    );
    return {
      for (final entry in pathsById.entries)
        if (entry.value.isNotEmpty) entry.value: entry.key,
    };
  }

  Set<String> spbCategoryPathsToUi(List<SpbWalletCategoryRecord> categories) {
    final byId = {for (final category in categories) category.id: category};
    final result = <String>{};
    String pathFor(SpbWalletCategoryRecord category) {
      final names = <String>[];
      var current = category;
      var guard = 0;
      while (guard++ < 64) {
        if (current.name.isNotEmpty) names.add(current.name);
        final parent = byId[current.parentId];
        if (parent == null) break;
        current = parent;
      }
      return names.reversed.join(' / ');
    }

    for (final category in categories) {
      final path = pathFor(category);
      if (path.isNotEmpty) result.add(path);
    }
    return result;
  }

  String defaultIconForCategoryPath(String path) {
    final normalized = path.toLowerCase();
    if (normalized.contains('пример') || normalized.contains('demo')) {
      if (normalized.contains('финанс')) return 'bank';
      if (normalized.contains('работ')) return 'briefcase';
      if (normalized.contains('сервис')) return 'globe';
      if (normalized.contains('документ')) return 'id';
      if (normalized.contains('доступ')) return 'key';
      return 'bookmark';
    }
    if (normalized.contains('кредит') ||
        normalized.contains('карта') ||
        normalized.contains('card')) {
      return 'card';
    }
    if (normalized.contains('личн') ||
        normalized.contains('паспорт') ||
        normalized.contains('документ') ||
        normalized.contains('personal')) {
      return normalized.contains('паспорт') || normalized.contains('документ')
          ? 'id'
          : 'contact';
    }
    if (normalized.contains('путеше') ||
        normalized.contains('ави') ||
        normalized.contains('билет') ||
        normalized.contains('travel') ||
        normalized.contains('flight')) {
      return 'plane';
    }
    if (normalized.contains('программ') ||
        normalized.contains('about') ||
        normalized.contains('spb')) {
      return 'info';
    }
    if (normalized.contains('банк') ||
        normalized.contains('финанс') ||
        normalized.contains('деньг') ||
        normalized.contains('money')) {
      return 'bank';
    }
    if (normalized.contains('почт') || normalized.contains('mail')) {
      return 'mail';
    }
    if (normalized.contains('работ') ||
        normalized.contains('проект') ||
        normalized.contains('office') ||
        normalized.contains('work')) {
      return 'briefcase';
    }
    if (normalized.contains('сервис') ||
        normalized.contains('сайт') ||
        normalized.contains('web') ||
        normalized.contains('internet')) {
      return 'globe';
    }
    if (normalized.contains('дом') || normalized.contains('home')) {
      return 'home';
    }
    if (normalized.contains('здоров') || normalized.contains('мед')) {
      return 'heart';
    }
    if (normalized.contains('сем') || normalized.contains('family')) {
      return 'family';
    }
    if (normalized.contains('покуп') || normalized.contains('shop')) {
      return 'cart';
    }
    if (normalized.contains('архив') || normalized.contains('archive')) {
      return 'snowflake';
    }
    return 'folder';
  }

  void modernSetState(VoidCallback fn) => setState(fn);

  @override
  Widget build(BuildContext context) {
    synchronizeWindowMode();
    if (!unlocked) {
      inactivityTimer?.cancel();
      inactivityTimer = null;
      ensureLockedExitTimer();
      return Listener(
        behavior: HitTestBehavior.translucent,
        onPointerDown: (_) => recordLockedUserActivity(),
        onPointerMove: (_) => recordLockedUserActivity(),
        onPointerSignal: (_) => recordLockedUserActivity(),
        child: Focus(
          canRequestFocus: false,
          onKeyEvent: (_, __) {
            recordLockedUserActivity();
            return KeyEventResult.ignored;
          },
          child: buildLocked(),
        ),
      );
    }
    lockedExitTimer?.cancel();
    lockedExitTimer = null;
    ensureInactivityTimer();
    final shell = LayoutBuilder(
      builder: (context, constraints) {
        final portraitTablet = constraints.maxHeight > constraints.maxWidth &&
            min(constraints.maxWidth, constraints.maxHeight) >= 600;
        final mobile = constraints.maxWidth < 700 ||
            constraints.maxHeight < 500 ||
            portraitTablet;
        if (!mobile) return buildSpbDesktopShell();
        return skinTokens.isRetro
            ? buildSpbMobileShell()
            : buildModernMobileShell();
      },
    );
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (_) => recordUserActivity(),
      onPointerMove: (_) => recordUserActivity(),
      onPointerHover: (_) => recordUserActivity(),
      onPointerSignal: (_) => recordUserActivity(),
      child: Focus(
        canRequestFocus: false,
        onKeyEvent: (_, __) {
          recordUserActivity();
          return KeyEventResult.ignored;
        },
        child: shell,
      ),
    );
  }

  static const _spbRightPanel = Color(0xffc7d9ea);
  static const _spbBorder = Color(0xffb7b7b7);

  Widget spbWorkspaceScrollbarTheme(Widget child) {
    return ScrollbarTheme(
      data: Theme.of(context).scrollbarTheme.copyWith(
            thickness: const WidgetStatePropertyAll<double>(
              WorkspaceGeometry.treeScrollbar,
            ),
          ),
      child: child,
    );
  }

  Widget spbFolderGridScrollbar({
    required bool enabled,
    required Widget child,
  }) {
    if (!enabled) return child;
    return Scrollbar(
      key: const Key('spbFolderGridScrollbar'),
      controller: spbFolderGridScrollController,
      thumbVisibility: true,
      trackVisibility: true,
      interactive: true,
      child: child,
    );
  }

  Widget spbTemplateGridScrollbar({
    required bool enabled,
    required Widget child,
  }) {
    if (!enabled) return child;
    return Scrollbar(
      key: const Key('spbTemplateGridScrollbar'),
      controller: spbTemplateGridScrollController,
      thumbVisibility: true,
      trackVisibility: true,
      interactive: true,
      child: child,
    );
  }

  Widget spbResourceIcon(String fileName, double size) => spbPackedImage(
        'spb://apk_icons/res/drawable-hdpi/$fileName',
        width: size,
        height: size,
        fit: BoxFit.contain,
        filterQuality: FilterQuality.medium,
        fallback: Icon(Icons.image_outlined, size: size),
      );

  Widget spbSizedDataIcon(String iconId, double size, {Color? fallbackColor}) {
    final embeddedBytes = spbEmbeddedIconPngs[iconId.toUpperCase()];
    if (embeddedBytes != null) {
      return Image.memory(
        embeddedBytes,
        width: size,
        height: size,
        fit: BoxFit.contain,
        filterQuality: FilterQuality.medium,
        errorBuilder: (_, __, ___) => Icon(
          Icons.vpn_key_outlined,
          size: size,
          color: fallbackColor ?? const Color(0xffd79a00),
        ),
      );
    }
    final asset = spbPngIconAsset(iconId);
    if (asset != null) {
      return spbPackedImage(
        asset,
        width: size,
        height: size,
        fit: BoxFit.contain,
        filterQuality: FilterQuality.medium,
        fallback: Icon(
          templateIconGlyph(iconId),
          size: size,
          color: fallbackColor ?? const Color(0xffd79a00),
        ),
      );
    }
    return Icon(
      templateIconGlyph(iconId),
      size: size,
      color: fallbackColor ?? const Color(0xffd79a00),
    );
  }

  Widget spbCurrentFolderHeaderIcon() {
    const size = WorkspaceGeometry.smallIcon;
    final icon = selectedCategoryPath.isEmpty
        ? spbResourceIcon('icon_wallets.png', size)
        : spbSizedDataIcon(
            categoryIconsByPath[selectedCategoryPath] ??
                defaultIconForCategoryPath(selectedCategoryPath),
            size,
            fallbackColor: categoryPictogramColor(
              categoryColorsByPath[selectedCategoryPath],
            ),
          );
    return SizedBox.square(
      key: ValueKey('spbCurrentFolderHeaderIcon-$selectedCategoryPath'),
      dimension: size,
      child: icon,
    );
  }

  Widget spbSectionHeader(
    String title, {
    Widget? leading,
    Widget? trailing,
    double height = WorkspaceGeometry.headerHeight,
    double fontSize = WorkspaceGeometry.headingFontSize,
    EdgeInsets padding = const EdgeInsets.only(left: 12, right: 6),
    bool bold = true,
    bool alignTrailingToTitleBaseline = false,
  }) {
    final t = skinTokens;
    if (!t.isRetro) {
      return Container(
        height: height,
        padding: padding,
        decoration: BoxDecoration(
          color: t.work,
          border: Border(bottom: BorderSide(color: t.outline)),
        ),
        child: Row(
          children: [
            if (leading != null) ...[
              leading,
              const SizedBox(width: 8),
            ],
            Expanded(
              child: Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: fontSize,
                  fontWeight: bold ? FontWeight.w600 : FontWeight.normal,
                  color: t.onSurface,
                ),
              ),
            ),
            if (trailing != null) trailing,
          ],
        ),
      );
    }
    return Container(
      height: height,
      padding: padding,
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          colors: [Color(0xffa9c9e3), Color(0xffe9f1f8)],
        ),
        border: Border(bottom: BorderSide(color: _spbBorder)),
      ),
      child: Row(
        children: [
          if (leading != null) ...[
            leading,
            const SizedBox(width: 7),
          ],
          if (alignTrailingToTitleBaseline && trailing != null)
            Expanded(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.baseline,
                textBaseline: TextBaseline.alphabetic,
                children: [
                  Expanded(
                    child: Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: fontSize,
                        fontWeight: bold ? FontWeight.bold : FontWeight.normal,
                      ),
                    ),
                  ),
                  trailing,
                ],
              ),
            )
          else ...[
            Expanded(
              child: Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: fontSize,
                  fontWeight: bold ? FontWeight.bold : FontWeight.normal,
                ),
              ),
            ),
            if (trailing != null) trailing,
          ],
        ],
      ),
    );
  }

  Widget buildSpbSearchBar({
    bool mobile = false,
    double? desktopNavigatorWidth,
    double? desktopActionsPanelWidth,
  }) {
    if (!skinTokens.isRetro && !mobile) return buildModernToolbar();
    final android = defaultTargetPlatform == TargetPlatform.android;
    final enlarged = android || isDesktopTargetPlatform;
    final searchScale = enlarged ? 1.1 : 1.0;
    final searchField = SizedBox(
      height: WorkspaceGeometry.searchHeight,
      child: TextField(
        key: const Key('spbSearchInput'),
        controller: searchController,
        onChanged: updateSpbSearch,
        onSubmitted: submitSpbSearch,
        textInputAction: TextInputAction.search,
        textAlignVertical: TextAlignVertical.center,
        style: WorkspaceGeometry.searchTextStyle.copyWith(
          fontSize: WorkspaceGeometry.searchFontSize * searchScale,
        ),
        decoration: InputDecoration(
          isDense: true,
          filled: true,
          fillColor: const Color(0xffffffff),
          border: const OutlineInputBorder(
            borderRadius: BorderRadius.zero,
            borderSide: BorderSide(color: Colors.black87, width: 1),
          ),
          enabledBorder: const OutlineInputBorder(
            borderRadius: BorderRadius.zero,
            borderSide: BorderSide(color: Colors.black87, width: 1),
          ),
          focusedBorder: const OutlineInputBorder(
            borderRadius: BorderRadius.zero,
            borderSide: BorderSide(color: Colors.black, width: 1),
          ),
          contentPadding: const EdgeInsets.only(left: 4),
          suffixIcon: buildSearchClearButton(
            const Key('spbClearSearchButton'),
          ),
          suffixIconConstraints: const BoxConstraints.tightFor(
            width: WorkspaceGeometry.searchHeight,
            height: WorkspaceGeometry.searchHeight,
          ),
        ),
      ),
    );
    return Container(
      height: WorkspaceGeometry.searchToolbarHeight,
      color: appWindowBackgroundColor,
      padding: EdgeInsets.only(left: 11, right: enlarged ? 0 : 11),
      child: Row(
        children: [
          if (!mobile || MediaQuery.sizeOf(context).width >= 316) ...[
            Text(
              'Поиск',
              style: TextStyle(
                fontSize: WorkspaceGeometry.searchFontSize * searchScale,
                fontWeight: FontWeight.bold,
                color: const Color(0xff202020),
              ),
            ),
            const SizedBox(width: 8),
          ],
          if (mobile)
            Expanded(child: searchField)
          else
            SizedBox(width: WorkspaceGeometry.searchWidth, child: searchField),
          if (enlarged && !mobile) const Spacer(),
          const SizedBox(width: 6),
          buildSpbSearchButton(
            key: const Key('spbSubmitSearchButton'),
            icon: Icons.search,
            tooltip: 'Точное совпадение',
            selected: spbExactSearch,
            gradient: const [Color(0xff42bff5), Color(0xff006fc4)],
            onTap: () => submitExactSpbSearch(searchController.text),
          ),
          if (!mobile && !enlarged) const Spacer(),
          const SizedBox(width: 4),
          buildSpbSearchButton(
            key: spbSessionUndoButtonKey,
            icon: Icons.undo,
            tooltip: 'Отменить изменения этой сессии',
            gradient: const [Color(0xffffdc58), Color(0xffc58a00)],
            onTap: showSessionUndoMenu,
          ),
          const SizedBox(width: 4),
          buildSpbSearchButton(
            key: const Key('spbForceCloseButton'),
            icon: Icons.power_settings_new,
            tooltip: 'Сохранить базу и закрыть программу',
            gradient: const [Color(0xffff5a5f), Color(0xffa90000)],
            onTap: exitApplication,
          ),
        ],
      ),
    );
  }

  Future<void> showSessionUndoMenu() async {
    final overlay = activeRenderBox(Overlay.of(context).context);
    final button = activeRenderBoxForKey(spbSessionUndoButtonKey);
    if (button == null || overlay == null) return;
    final offset = button.localToGlobal(Offset.zero, ancestor: overlay);
    final selected = await showSkinMenu<int>(
      context: context,
      position: RelativeRect.fromLTRB(
        offset.dx,
        offset.dy + button.size.height,
        overlay.size.width - offset.dx - button.size.width,
        0,
      ),
      items: sessionUndoHistory.isEmpty
          ? const [
              PopupMenuItem<int>(
                enabled: false,
                child: ContextMenuLabel('Нет изменений для отмены',
                    icon: Icons.undo),
              ),
            ]
          : [
              const PopupMenuItem<int>(
                key: Key('sessionUndoAll'),
                value: -1,
                child: ContextMenuLabel('Отменить все изменения',
                    icon: Icons.undo),
              ),
              const PopupMenuDivider(),
              for (var index = sessionUndoHistory.length - 1;
                  index >= 0;
                  index--)
                PopupMenuItem<int>(
                  value: index,
                  child: ContextMenuLabel(sessionUndoHistory[index].label,
                      icon: Icons.undo, maxLines: 2),
                ),
            ],
    );
    if (selected != null && mounted) {
      await restoreSessionUndoAt(selected == -1 ? 0 : selected,
          allChanges: selected == -1);
    }
  }

  Widget buildSpbSearchButton({
    required Key key,
    required IconData icon,
    required String tooltip,
    required List<Color> gradient,
    required VoidCallback onTap,
    bool selected = false,
  }) {
    final scale = defaultTargetPlatform == TargetPlatform.android ||
            isDesktopTargetPlatform
        ? 1.1
        : 1.0;
    final dimension = WorkspaceGeometry.searchHeight * scale;
    final t = skinTokens;
    if (!t.isRetro) {
      return SizedBox(
        key: key,
        width: dimension,
        height: dimension,
        child: Tooltip(
          message: tooltip,
          child: Material(
            color: selected ? t.primaryContainer : t.s2,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(10),
              side: selected
                  ? BorderSide(color: t.primary, width: 2)
                  : BorderSide.none,
            ),
            child: InkWell(
              borderRadius: BorderRadius.circular(10),
              onTap: onTap,
              child: Icon(
                icon,
                color: selected ? t.onPrimaryContainer : t.onSurfaceVariant,
                size: WorkspaceGeometry.smallIcon * scale,
              ),
            ),
          ),
        ),
      );
    }
    return SizedBox(
      key: key,
      width: dimension,
      height: dimension,
      child: OverflowBox(
        minHeight: dimension,
        maxHeight: dimension,
        child: SizedBox(
          width: dimension,
          height: dimension,
          child: Tooltip(
            message: tooltip,
            child: Material(
              color: Colors.transparent,
              child: Ink(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: gradient,
                  ),
                  borderRadius: BorderRadius.circular(2.7),
                  border: Border.all(
                    color: selected
                        ? const Color(0xffffdc58)
                        : const Color(0x99000000),
                    width: selected ? 2 : 1,
                  ),
                ),
                child: InkWell(
                  borderRadius: BorderRadius.circular(2.7),
                  onTap: onTap,
                  child: Icon(icon,
                      color: Colors.white,
                      size: WorkspaceGeometry.smallIcon * scale),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  void submitSpbSearch(String value) {
    updateSpbSearch(value);
  }

  void submitExactSpbSearch(String value) {
    updateSpbSearch(value);
    setState(() {
      spbExactSearch = value.trim().isNotEmpty;
    });
  }

  void updateSpbSearch(String value) {
    final query = value.trim();
    final size = MediaQuery.sizeOf(context);
    final portraitTablet =
        size.height > size.width && min(size.width, size.height) >= 600;
    final narrowLayout =
        size.width < 700 || size.height < 500 || portraitTablet;
    setState(() {
      spbSubmittedSearchQuery = query;
      spbExactSearch = false;
      if (query.isNotEmpty &&
          (defaultTargetPlatform == TargetPlatform.android || narrowLayout)) {
        mobilePane = 1;
      }
    });
  }

  void clearSearch() {
    searchController.clear();
    setState(() {
      spbSubmittedSearchQuery = '';
      spbExactSearch = false;
    });
  }

  Widget buildSearchClearButton(Key key) {
    if (searchController.text.isEmpty) return const SizedBox.shrink();
    return IconButton(
      key: key,
      tooltip: 'Очистить поиск',
      padding: EdgeInsets.zero,
      visualDensity: VisualDensity.compact,
      icon: const Icon(Icons.close, size: 16),
      onPressed: clearSearch,
    );
  }

  static const _englishKeyboard = "`qwertyuiop[]asdfghjkl;'zxcvbnm,.";
  static const _russianKeyboard = 'ёйцукенгшщзхъфывапролджэячсмитьбю';

  String spbSwapKeyboardLayout(String value) {
    final buffer = StringBuffer();
    for (final rune in value.toLowerCase().runes) {
      final character = String.fromCharCode(rune);
      final englishIndex = _englishKeyboard.indexOf(character);
      if (englishIndex >= 0) {
        buffer.write(_russianKeyboard[englishIndex]);
        continue;
      }
      final russianIndex = _russianKeyboard.indexOf(character);
      buffer.write(
        russianIndex >= 0 ? _englishKeyboard[russianIndex] : character,
      );
    }
    return buffer.toString();
  }

  String spbTransliterate(String value) {
    const replacements = <String, String>{
      'а': 'a',
      'б': 'b',
      'в': 'v',
      'г': 'g',
      'д': 'd',
      'е': 'e',
      'ё': 'e',
      'ж': 'zh',
      'з': 'z',
      'и': 'i',
      'й': 'y',
      'к': 'k',
      'л': 'l',
      'м': 'm',
      'н': 'n',
      'о': 'o',
      'п': 'p',
      'р': 'r',
      'с': 's',
      'т': 't',
      'у': 'u',
      'ф': 'f',
      'х': 'h',
      'ц': 'ts',
      'ч': 'ch',
      'ш': 'sh',
      'щ': 'sch',
      'ъ': '',
      'ы': 'y',
      'ь': '',
      'э': 'e',
      'ю': 'yu',
      'я': 'ya',
    };
    final buffer = StringBuffer();
    for (final rune in value.toLowerCase().runes) {
      final character = String.fromCharCode(rune);
      buffer.write(replacements[character] ?? character);
    }
    return buffer.toString();
  }

  Set<String> spbSearchVariants(String value) {
    final normalized = value.toLowerCase().trim();
    final swapped = spbSwapKeyboardLayout(normalized);
    return {
      normalized,
      swapped,
      spbTransliterate(normalized),
      spbTransliterate(swapped),
    }..removeWhere((entry) => entry.isEmpty);
  }

  int spbEditDistance(String left, String right) {
    var previous = List<int>.generate(right.length + 1, (index) => index);
    for (var leftIndex = 0; leftIndex < left.length; leftIndex++) {
      final current = <int>[leftIndex + 1];
      for (var rightIndex = 0; rightIndex < right.length; rightIndex++) {
        final substitution = previous[rightIndex] +
            (left[leftIndex] == right[rightIndex] ? 0 : 1);
        current.add(
          min(
            min(current[rightIndex] + 1, previous[rightIndex + 1] + 1),
            substitution,
          ),
        );
      }
      previous = current;
    }
    return previous.last;
  }

  bool spbWordsHaveSimilarSpelling(String text, String query) {
    final textWords = spbTransliterate(text)
        .split(RegExp(r'[^a-z0-9]+'))
        .where((word) => word.isNotEmpty)
        .toList();
    final queryWords = spbTransliterate(query)
        .split(RegExp(r'[^a-z0-9]+'))
        .where((word) => word.length >= 4)
        .toList();
    if (queryWords.isEmpty) return false;
    return queryWords.every((queryWord) {
      final tolerance = queryWord.length >= 8 ? 2 : 1;
      return textWords.any(
        (textWord) =>
            (textWord.length - queryWord.length).abs() <= tolerance &&
            spbEditDistance(textWord, queryWord) <= tolerance,
      );
    });
  }

  bool spbSearchMatches(String text, String query) {
    final textVariants = spbSearchVariants(text);
    final queryVariants = spbSearchVariants(query);
    for (final queryVariant in queryVariants) {
      if (textVariants
          .any((textVariant) => textVariant.contains(queryVariant))) {
        return true;
      }
      if (textVariants.any(
        (textVariant) => spbWordsHaveSimilarSpelling(textVariant, queryVariant),
      )) {
        return true;
      }
    }
    return false;
  }

  bool spbExactSearchMatches(Iterable<String> values, String query) {
    final normalizedQuery = query.trim().toLowerCase();
    if (normalizedQuery.isEmpty) return false;
    return values.any(
      (value) => value.trim().toLowerCase() == normalizedQuery,
    );
  }

  List<String> spbMatchingFolderPaths(String query) {
    if (query.isEmpty) return const [];
    final allPaths = <String>{};
    for (final category in existingCategories()) {
      final parts = categoryParts(category);
      for (var index = 1; index <= parts.length; index++) {
        allPaths.add(parts.take(index).join(' / '));
      }
    }
    return allPaths.where((path) {
      if (!spbExactSearch) return spbSearchMatches(path, query);
      final parts = categoryParts(path);
      return spbExactSearchMatches(
        [path, if (parts.isNotEmpty) parts.last],
        query,
      );
    }).toList()
      ..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
  }

  List<SecretItem> spbMatchingCards(String query) {
    if (query.isEmpty) return const [];
    return items.where((item) {
      final template = templateFor(item.templateId);
      final searchableValues = <String>[
        item.title,
        item.category,
        template.name,
        template.displayName,
        ...item.values.values,
      ];
      if (spbExactSearch) {
        return spbExactSearchMatches(searchableValues, query);
      }
      return spbSearchMatches(searchableValues.join(' '), query);
    }).toList()
      ..sort((a, b) => a.title.toLowerCase().compareTo(b.title.toLowerCase()));
  }

  Widget buildSpbDesktopShell() {
    final t = skinTokens;
    // Light/Dark: the line turns primary under the pointer; on an Android
    // tablet a visible handle and a 24 dp grab zone replace the thin line.
    final touchSplitters =
        !t.isRetro && defaultTargetPlatform == TargetPlatform.android;
    Color? splitterColor(String name) => t.isRetro
        ? null
        : modernHoveredSplitter == name
            ? t.primary
            : t.splitter;
    double splitterThickness(String name) =>
        !t.isRetro && modernHoveredSplitter == name ? 2 : 1;
    Widget? splitterHandle() => touchSplitters
        ? Center(
            child: Container(
              width: 7,
              height: 36,
              decoration: BoxDecoration(
                color: t.thumb,
                borderRadius: BorderRadius.circular(4),
              ),
            ),
          )
        : null;
    void hoverSplitter(String? name) {
      if (t.isRetro || modernHoveredSplitter == name) return;
      setState(() => modernHoveredSplitter = name);
    }

    return Scaffold(
      backgroundColor: t.isRetro ? appWindowBackgroundColor : t.bg,
      body: SafeArea(
        child: LayoutBuilder(
          builder: (context, constraints) {
            const rightDividerWidth = WorkspaceGeometry.divider;
            const minimumNavigatorWidth = 160.0;
            const minimumCenterWidth = 160.0;
            const minimumRightPanelWidth = 180.0;
            final splitterHitWidth = touchSplitters ? 24.0 : 9.0;
            final availablePanelWidth =
                constraints.maxWidth - rightDividerWidth * 2;
            final defaultRightPanelWidth =
                availablePanelWidth * WorkspaceGeometry.defaultActionsFraction;
            final maximumRightPanelWidth = max(
              minimumRightPanelWidth,
              availablePanelWidth - minimumNavigatorWidth - minimumCenterWidth,
            );
            final rightPanelWidth =
                (spbActionsPanelWidth ?? defaultRightPanelWidth)
                    .clamp(minimumRightPanelWidth, maximumRightPanelWidth)
                    .toDouble();
            final maximumNavigatorWidth = max(
              minimumNavigatorWidth,
              availablePanelWidth - rightPanelWidth - minimumCenterWidth,
            );
            final defaultNavigatorWidth = availablePanelWidth *
                WorkspaceGeometry.defaultNavigatorFraction;
            final navigatorWidth = (spbNavigatorWidth ?? defaultNavigatorWidth)
                .clamp(minimumNavigatorWidth, maximumNavigatorWidth)
                .toDouble();
            return Column(
              children: [
                buildSpbSearchBar(
                  desktopNavigatorWidth: navigatorWidth,
                  desktopActionsPanelWidth: rightPanelWidth,
                ),
                Expanded(
                  child: Stack(
                    children: [
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          SizedBox(
                            width: navigatorWidth,
                            child: spbWorkspaceScrollbarTheme(
                              buildSpbNavigator(navigatorWidth),
                            ),
                          ),
                          VerticalDivider(
                            width: WorkspaceGeometry.divider,
                            thickness: splitterThickness('navigator'),
                            color: splitterColor('navigator'),
                          ),
                          Expanded(
                            child: Focus(
                              key: const Key('spbCentralWorkspaceFocus'),
                              focusNode: spbCentralWorkspaceFocusNode,
                              onKeyEvent: handleSpbCentralWorkspaceKeyEvent,
                              child: KeyedSubtree(
                                  key: iconPickerWorkspaceKey,
                                  child: withCreateButton(
                                    spbWorkspaceScrollbarTheme(
                                      iconLibraryOpen
                                          ? buildSpbIconWorkspace(
                                              showPersistentScrollbar: true,
                                            )
                                          : mobileTemplatesOpen
                                              ? buildSpbTemplateWorkspace(
                                                  showPersistentScrollbar: true,
                                                )
                                              : buildSpbFolderGrid(
                                                  showPersistentScrollbar: true,
                                                ),
                                    ),
                                  )),
                            ),
                          ),
                          VerticalDivider(
                            width: WorkspaceGeometry.divider,
                            thickness: splitterThickness('actions'),
                            color: splitterColor('actions'),
                          ),
                          SizedBox(
                            width: rightPanelWidth,
                            child: spbWorkspaceScrollbarTheme(
                              buildSpbActionsPanel(desktop: true),
                            ),
                          ),
                        ],
                      ),
                      Positioned(
                        left: navigatorWidth -
                            (splitterHitWidth - rightDividerWidth) / 2,
                        top: 0,
                        bottom: 0,
                        width: splitterHitWidth,
                        child: MouseRegion(
                          cursor: SystemMouseCursors.resizeColumn,
                          onEnter: (_) => hoverSplitter('navigator'),
                          onExit: (_) => hoverSplitter(null),
                          child: GestureDetector(
                            key: const Key('spbNavigatorSplitter'),
                            behavior: HitTestBehavior.opaque,
                            child: splitterHandle(),
                            onHorizontalDragUpdate: (details) {
                              setState(() {
                                spbNavigatorWidth =
                                    (navigatorWidth + details.delta.dx)
                                        .clamp(
                                          minimumNavigatorWidth,
                                          maximumNavigatorWidth,
                                        )
                                        .toDouble();
                              });
                            },
                          ),
                        ),
                      ),
                      Positioned(
                        left: constraints.maxWidth -
                            rightPanelWidth -
                            rightDividerWidth -
                            (splitterHitWidth - rightDividerWidth) / 2,
                        top: 0,
                        bottom: 0,
                        width: splitterHitWidth,
                        child: MouseRegion(
                          cursor: SystemMouseCursors.resizeColumn,
                          onEnter: (_) => hoverSplitter('actions'),
                          onExit: (_) => hoverSplitter(null),
                          child: GestureDetector(
                            key: const Key('spbActionsPanelSplitter'),
                            behavior: HitTestBehavior.opaque,
                            child: splitterHandle(),
                            onHorizontalDragUpdate: (details) {
                              setState(() {
                                spbActionsPanelWidth =
                                    (rightPanelWidth - details.delta.dx)
                                        .clamp(
                                          minimumRightPanelWidth,
                                          maximumRightPanelWidth,
                                        )
                                        .toDouble();
                              });
                            },
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget buildSpbMobileShell() {
    final modified = selectedVaultModifiedText;
    final cardsModeOpen = !mobileTemplatesOpen && !iconLibraryOpen;
    return Scaffold(
      backgroundColor: appWindowBackgroundColor,
      body: SafeArea(
        child: Column(
          children: [
            Container(
              height: WorkspaceGeometry.headerHeight,
              color: const Color(0xff7d7d7d),
              padding: const EdgeInsets.symmetric(horizontal: 6.5),
              child: Row(
                children: [
                  Image.asset(
                    'assets/branding/wallet_android.png',
                    key: const Key('spbMobileAppIcon'),
                    width: WorkspaceGeometry.smallIcon,
                    height: WorkspaceGeometry.smallIcon,
                    cacheWidth: 128,
                    fit: BoxFit.contain,
                  ),
                  const SizedBox(width: 7),
                  Expanded(
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.baseline,
                      textBaseline: TextBaseline.alphabetic,
                      children: [
                        Expanded(
                          child: Text(
                            selectedVaultTitle,
                            key: const Key('spbMobileWalletTitle'),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize:
                                  WorkspaceGeometry.navigatorHeadingFontSize,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ),
                        if (modified != null) ...[
                          const SizedBox(width: 8),
                          Text(
                            modified,
                            key: const Key('spbMobileVaultModified'),
                            maxLines: 1,
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: WorkspaceGeometry.fontSize,
                              fontWeight: FontWeight.normal,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
              ),
            ),
            buildSpbSearchBar(mobile: true),
            if (mobilePane == 0) ...[
              buildSpbMyCardsModeButton(
                  selected: cardsModeOpen, totalRightPadding: 0),
              if (cardsModeOpen)
                Expanded(
                  child: spbWorkspaceScrollbarTheme(
                    buildSpbTreeBody(
                      showWalletRoot: false,
                      showFolderCounts: skinTokens.isRetro,
                    ),
                  ),
                ),
              buildSpbTemplatesModeButton(
                selected: mobileTemplatesOpen,
                totalRightPadding: 0,
              ),
              if (mobileTemplatesOpen)
                Expanded(
                  child: spbWorkspaceScrollbarTheme(
                    buildSpbPinnedFolderTree(
                      (width) =>
                          buildSpbTemplateTree(fixedFolderRowWidth: width),
                    ),
                  ),
                ),
              buildSpbIconsModeButton(
                  selected: iconLibraryOpen, totalRightPadding: 0),
              if (iconLibraryOpen)
                Expanded(
                  child: spbWorkspaceScrollbarTheme(
                    buildSpbPinnedFolderTree(
                      (width) =>
                          buildSpbIconCatalogTree(fixedFolderRowWidth: width),
                    ),
                  ),
                ),
            ] else
              Expanded(
                child: spbWorkspaceScrollbarTheme(
                  iconLibraryOpen
                      ? switch (mobilePane) {
                          1 => withCreateButton(buildSpbIconWorkspace(
                              showPersistentScrollbar: true,
                            )),
                          _ => buildSpbActionsPanel(),
                        }
                      : mobileTemplatesOpen
                          ? switch (mobilePane) {
                              1 => withCreateButton(buildSpbTemplateWorkspace(
                                  showHeader: false,
                                  showPersistentScrollbar: true,
                                )),
                              _ => buildSpbActionsPanel(),
                            }
                          : switch (mobilePane) {
                              1 => withCreateButton(buildSpbFolderGrid(
                                  showPersistentScrollbar: true,
                                  allowItemDragging: false,
                                )),
                              _ => buildSpbActionsPanel(),
                            },
                ),
              ),
            buildSpbMobileArrows(
              allowBack: mobilePane > 0,
              allowForward: mobilePane < 2,
            ),
          ],
        ),
      ),
    );
  }

  Widget buildSpbMobileArrows({
    required bool allowBack,
    required bool allowForward,
  }) {
    return Container(
      height: 46,
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
      decoration: const BoxDecoration(
        color: appWindowBackgroundColor,
        border: Border(top: BorderSide(color: _spbBorder)),
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          _Spb3dArrowButton(
            key: const Key('mobilePaneBack'),
            icon: Icons.arrow_left,
            onPressed: allowBack ? () => setState(() => mobilePane--) : null,
          ),
          _Spb3dArrowButton(
            key: const Key('mobileFolderUp'),
            icon: Icons.arrow_drop_up,
            onPressed: !mobileTemplatesOpen &&
                    !iconLibraryOpen &&
                    mobilePane == 1 &&
                    selectedCategoryPath.isNotEmpty
                ? openParentSpbFolder
                : null,
          ),
          _Spb3dArrowButton(
            key: const Key('mobilePaneForward'),
            icon: Icons.arrow_right,
            onPressed: allowForward ? () => setState(() => mobilePane++) : null,
          ),
        ],
      ),
    );
  }

  void openParentSpbFolder() {
    final parts = categoryParts(selectedCategoryPath);
    if (parts.isNotEmpty) parts.removeLast();
    openSpbFolder(parts.join(' / '));
  }

  void openSpbFolder(String path) {
    final size = MediaQuery.sizeOf(context);
    final mobile = defaultTargetPlatform == TargetPlatform.android
        ? size.height >= size.width
        : size.width < 700;
    setState(() {
      iconLibraryOpen = false;
      selectedCategoryPath = path;
      selectedCategoryId = categoryIdsByPath[path];
      if (mobile) mobilePane = 1;
    });
  }

  void showSpbCardsMode() {
    setState(() {
      mobileTemplatesOpen = false;
      iconLibraryOpen = false;
      mobilePane = 0;
    });
  }

  void showSpbTemplatesMode() {
    searchController.clear();
    setState(() {
      mobileTemplatesOpen = true;
      iconLibraryOpen = false;
      mobilePane = 0;
      spbSubmittedSearchQuery = '';
      spbExactSearch = false;
      selectedTemplateFolder = null;
      if (templates.isNotEmpty &&
          !templates.any((template) => template.id == selectedTemplateId)) {
        selectedTemplateId = templates.first.id;
      }
    });
  }

  void showSpbIconsMode() {
    searchController.clear();
    setState(() {
      mobileTemplatesOpen = false;
      iconLibraryOpen = true;
      mobilePane = 0;
      spbSubmittedSearchQuery = '';
      spbExactSearch = false;
    });
    unawaited(ensureManagedIconLibraryLoaded());
  }

  Future<void> ensureManagedIconLibraryLoaded() async {
    if (iconLibraryLoading) return;
    setState(() {
      iconLibraryLoading = true;
      iconLibraryLoadError = null;
    });
    try {
      await loadManagedIconLibrary();
      if (!mounted) return;
      setState(() {
        iconLibraryLoading = false;
        iconLibraryLoadError = null;
      });
    } catch (error) {
      managedIconLibraryFuture = null;
      if (!mounted) return;
      setState(() {
        iconLibraryLoading = false;
        iconLibraryLoadError = error;
      });
    }
  }

  Widget buildSpbNavigator(double width) {
    final modified = selectedVaultModifiedText;
    final cardsModeOpen = !mobileTemplatesOpen && !iconLibraryOpen;
    final t = skinTokens;
    final rowWidth = max(0.0, width - WorkspaceGeometry.treeScrollbar);
    // Mode headers already have a right inset. Tree rows use 8 dp
    // plus the scrollbar gutter.
    final totalRightPadding =
        WorkspaceGeometry.treeScrollbar + 8 - (t.isRetro ? 7.5 : 16);
    return Material(
      color: t.isRetro ? Colors.white : t.nav,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          buildSpbCategoryDropTarget(
            categoryPath: '',
            child: spbRootCreationMenuTarget(
              key: const Key('spbVaultTitle'),
              child: !t.isRetro
                  ? buildModernNavigatorHeader()
                  : spbSectionHeader(
                      selectedVaultTitle,
                      fontSize: WorkspaceGeometry.navigatorHeadingFontSize,
                      padding: const EdgeInsets.only(left: 6.5, right: 6),
                      leading: Image.asset(
                        'assets/branding/wallet_android.png',
                        key: const Key('spbDesktopAppIcon'),
                        width: WorkspaceGeometry.smallIcon,
                        height: WorkspaceGeometry.smallIcon,
                        cacheWidth: 96,
                        fit: BoxFit.contain,
                      ),
                      bold: true,
                      alignTrailingToTitleBaseline: false,
                      trailing: modified == null
                          ? null
                          : Text(
                              modified,
                              key: const Key('spbDesktopVaultModified'),
                              maxLines: 1,
                              style: const TextStyle(
                                fontSize: WorkspaceGeometry.fontSize,
                                fontWeight: FontWeight.normal,
                              ),
                            ),
                    ),
            ),
          ),
          buildSpbMyCardsModeButton(
            selected: cardsModeOpen,
            totalRightPadding: totalRightPadding,
          ),
          if (!cardsModeOpen)
            buildSpbTemplatesModeButton(
              selected: mobileTemplatesOpen,
              totalRightPadding: totalRightPadding,
            ),
          if (iconLibraryOpen)
            buildSpbIconsModeButton(
              selected: true,
              totalRightPadding: totalRightPadding,
            ),
          Expanded(
            child: Scrollbar(
              key: const Key('spbNavigatorScrollbar'),
              controller: spbNavigatorScrollController,
              thumbVisibility: true,
              trackVisibility: true,
              interactive: true,
              child: iconLibraryOpen
                  ? buildSpbIconCatalogTree(
                      compactRows: true,
                      fixedFolderRowWidth: rowWidth,
                      scrollController: spbNavigatorScrollController,
                    )
                  : mobileTemplatesOpen
                      ? buildSpbTemplateTree(
                          compactRows: true,
                          fixedFolderRowWidth: rowWidth,
                          scrollController: spbNavigatorScrollController,
                        )
                      : buildSpbTreeBody(
                          compactRows: true,
                          showWalletRoot: false,
                          showFolderCounts: true,
                          scrollController: spbNavigatorScrollController,
                        ),
            ),
          ),
          if (!t.isRetro && (cardsModeOpen || mobileTemplatesOpen))
            Divider(height: 1, color: t.outline),
          if (cardsModeOpen) ...[
            buildSpbTemplatesModeButton(
              selected: false,
              totalRightPadding: totalRightPadding,
            ),
            buildSpbIconsModeButton(
              selected: false,
              totalRightPadding: totalRightPadding,
            ),
          ] else if (mobileTemplatesOpen)
            buildSpbIconsModeButton(
              selected: false,
              totalRightPadding: totalRightPadding,
            ),
          if (!t.isRetro) const SizedBox(height: 6),
        ],
      ),
    );
  }

  int get spbRecordTotal {
    final folders = <String>{};
    for (final category in existingCategories()) {
      final parts = categoryParts(category);
      for (var depth = 1; depth <= parts.length; depth++) {
        folders.add(parts.take(depth).join(' / '));
      }
    }
    return items.length + folders.length;
  }

  TextStyle get workspaceCountStyle => TextStyle(
        fontSize: 16,
        fontWeight: FontWeight.normal,
        color: skinTokens.isRetro ? null : skinTokens.onSurface,
      );

  Widget buildSpbModeTotal(String section, String value, double rightPadding) =>
      Padding(
        padding: EdgeInsets.only(left: 5, right: rightPadding),
        child: Text(
          value,
          key: ValueKey('spbModeTotal-$section'),
          style: workspaceCountStyle,
        ),
      );

  Widget buildSpbMyCardsModeButton({
    required bool selected,
    double? totalRightPadding,
  }) =>
      buildSpbModeButton(
        key: const Key('spbMyCardsModeButton'),
        label: 'Мои записи',
        iconFile: 'icon_wallets.png',
        selected: selected,
        onTap: showSpbCardsMode,
        opensRootCreationMenu: true,
        trailing: totalRightPadding == null
            ? null
            : buildSpbModeTotal(
                'records', '$spbRecordTotal', totalRightPadding),
      );

  Widget buildSpbTemplatesModeButton({
    required bool selected,
    double? totalRightPadding,
  }) =>
      buildSpbModeButton(
        key: const Key('spbTemplatesModeButton'),
        label: 'Шаблоны',
        iconFile: 'icon_templates.png',
        selected: selected,
        onTap: showSpbTemplatesMode,
        opensTemplateCreationMenu: true,
        trailing: totalRightPadding == null
            ? null
            : buildSpbModeTotal(
                'templates', '${templates.length}', totalRightPadding),
      );

  Widget buildSpbIconsModeButton({
    required bool selected,
    double? totalRightPadding,
  }) =>
      buildSpbModeButton(
        key: const Key('spbIconsModeButton'),
        label: 'Иконки',
        iconWidget: buildIconsModeImage(),
        selected: selected,
        onTap: showSpbIconsMode,
        trailing: totalRightPadding == null
            ? null
            : buildSpbIconsModeTotal(totalRightPadding),
      );

  Widget buildSpbIconsModeTotal(double rightPadding) {
    final library = managedIconLibraryFuture;
    if (spbIconTotalLibrary != library ||
        (library == null &&
            spbIconTotalThirdPartyAssets != thirdPartyIconAssets)) {
      spbIconTotalLibrary = library;
      spbIconTotalThirdPartyAssets = thirdPartyIconAssets;
      spbIconTotalFuture = null;
    }
    // Read the total without populating the image caches used by other views.
    return FutureBuilder<int>(
      future: spbIconTotalFuture ??=
          library == null ? readManagedIconTotal() : library.then((_) => 0),
      builder: (context, snapshot) {
        if (snapshot.connectionState != ConnectionState.done) {
          return buildSpbModeTotal('icons', '…', rightPadding);
        }
        if (snapshot.hasError) {
          return buildSpbModeTotal('icons', '—', rightPadding);
        }
        final count = library == null
            ? snapshot.data!
            : allManagedIconIds()
                .where((id) => !hiddenManagedIconIds.contains(id))
                .length;
        return buildSpbModeTotal('icons', '$count', rightPadding);
      },
    );
  }

  Widget buildIconsModeImage() {
    return FutureBuilder<Uint8List>(
      future: loadIconsModeImage(),
      builder: (context, snapshot) {
        final bytes = snapshot.data;
        if (bytes == null) {
          return const SizedBox.square(
              dimension: WorkspaceGeometry.sectionIcon);
        }
        return Image.memory(bytes,
            width: WorkspaceGeometry.sectionIcon,
            height: WorkspaceGeometry.sectionIcon,
            fit: BoxFit.contain);
      },
    );
  }

  Widget buildSpbModeButton({
    Key? key,
    required String label,
    String? iconFile,
    IconData? icon,
    Widget? iconWidget,
    required bool selected,
    required VoidCallback onTap,
    bool opensRootCreationMenu = false,
    bool opensTemplateCreationMenu = false,
    Widget? trailing,
  }) {
    final t = skinTokens;
    final leadingIcon = iconWidget ??
        (iconFile == null
            ? Icon(
                icon ?? Icons.folder_outlined,
                size: WorkspaceGeometry.sectionIcon,
                color: t.isRetro ? const Color(0xff33434f) : t.onSurfaceVariant,
              )
            : spbResourceIcon(iconFile, WorkspaceGeometry.sectionIcon));
    final button = !t.isRetro
        ? buildModernModeRow(
            label: label,
            leading: leadingIcon,
            selected: selected,
            trailing: trailing,
          )
        : WorkspaceSectionBar(
            label: label,
            trailing: trailing,
            selected: selected,
            showBottomBorder: true,
            alwaysHighlighted: true,
            leading: iconWidget ??
                (iconFile == null
                    ? Icon(
                        icon ?? Icons.folder_outlined,
                        size: WorkspaceGeometry.sectionIcon,
                        color: const Color(0xff33434f),
                      )
                    : spbResourceIcon(iconFile, WorkspaceGeometry.sectionIcon)),
          );
    final surface = Material(
      color: t.isRetro ? const Color(0xffdbeaf5) : Colors.transparent,
      child: opensRootCreationMenu
          ? spbRootCreationMenuTarget(child: button)
          : InkWell(onTap: onTap, child: button),
    );
    final menuSurface = opensTemplateCreationMenu
        ? spbTemplateCreationMenuTarget(child: surface)
        : surface;
    return KeyedSubtree(
      key: key,
      child: opensRootCreationMenu
          ? buildSpbCategoryDropTarget(categoryPath: '', child: surface)
          : menuSurface,
    );
  }

  Widget spbTemplateCreationMenuTarget({required Widget child}) =>
      GestureDetector(
        behavior: HitTestBehavior.translucent,
        onSecondaryTapDown: (details) =>
            showSpbTemplateImportMenu(details.globalPosition),
        onLongPressStart: (details) =>
            showSpbTemplateImportMenu(details.globalPosition),
        child: child,
      );

  Widget spbRootCreationMenuTarget({Key? key, required Widget child}) {
    Offset? primaryTapPosition;
    void openMenu(Offset position) {
      unawaited(showSpbRootCreationMenu(position));
    }

    return InkWell(
      key: key,
      onTapDown: (details) => primaryTapPosition = details.globalPosition,
      onTap: () {
        final position = primaryTapPosition;
        if (position != null) openMenu(position);
      },
      onLongPress: () {
        final position = primaryTapPosition;
        if (position != null) openMenu(position);
      },
      onSecondaryTapDown: (details) => openMenu(details.globalPosition),
      child: child,
    );
  }

  Future<void> showSpbRootCreationMenu(Offset globalPosition) async {
    searchController.clear();
    setState(() {
      mobileTemplatesOpen = false;
      iconLibraryOpen = false;
      mobilePane = 0;
      spbSubmittedSearchQuery = '';
      selectedCategoryPath = '';
      selectedCategoryId = null;
    });
    await Future<void>.delayed(Duration.zero);
    if (!mounted) return;
    await showSpbCreationMenu(
      globalPosition,
      destinationCategoryPath: '',
    );
  }

  Widget spbExpansionMark(bool expanded, {double? dimension}) {
    final size = dimension ?? WorkspaceGeometry.expansionSize;
    final t = skinTokens;
    if (!t.isRetro) {
      return SizedBox.square(
        dimension: size,
        child: OverflowBox(
          maxWidth: 16,
          maxHeight: 16,
          child: Icon(
            expanded ? Icons.expand_more : Icons.chevron_right,
            size: 16,
            color: t.onSurfaceVariant,
          ),
        ),
      );
    }
    return Container(
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: const Color(0xfff5f5f5),
        border: Border.all(color: const Color(0xff8d9aa3)),
      ),
      child: expanded
          ? Text(
              '−',
              style: TextStyle(
                color: const Color(0xff526b7d),
                fontSize: 8 * size / WorkspaceGeometry.expansionSize,
                height: 0.9,
                fontWeight: FontWeight.w700,
              ),
            )
          : Icon(
              Icons.add,
              color: const Color(0xff526b7d),
              size: 7 * size / WorkspaceGeometry.expansionSize,
              weight: 700,
            ),
    );
  }

  Widget spbCardIconWithAttachmentMark({
    required SecretItem item,
    required CardTemplate template,
    required double dimension,
    required Key attachmentMarkKey,
  }) {
    final scale = dimension / 50.25;
    final markSize = 16.33125 * scale;
    final previousMarkHeight = 14.586 * scale;
    final circleBottom = (2 * scale) - ((markSize - previousMarkHeight) / 2);
    return SizedBox(
      width: dimension,
      height: dimension,
      child: Stack(
        clipBehavior: Clip.none,
        alignment: Alignment.center,
        children: [
          spbSizedDataIcon(
            itemIconId(item, template),
            dimension,
            fallbackColor: skinTokens.isRetro
                ? itemPictogramColor(item, template)
                : skinTileForItem(item).icon,
          ),
          if (item.attachments.any((attachment) => !attachment.deleted))
            Positioned(
              key: attachmentMarkKey,
              right: 2 * scale,
              bottom: circleBottom,
              width: markSize,
              height: markSize,
              child: ClipOval(
                child: Image.asset(
                  'assets/ui/attachment_mark.png',
                  fit: BoxFit.cover,
                  filterQuality: FilterQuality.high,
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget pinSpbTreeHeader(Widget child) => Builder(
        builder: (context) {
          final position =
              Scrollable.of(context, axis: Axis.horizontal).position;
          return AnimatedBuilder(
            animation: position,
            child: child,
            builder: (context, child) => Transform.translate(
              offset: Offset(position.pixels, 0),
              child: child,
            ),
          );
        },
      );

  Widget pinSpbTreeRow(double? width, Widget row) => width == null
      ? row
      : Align(
          alignment: Alignment.centerLeft,
          child: pinSpbTreeHeader(SizedBox(width: width, child: row)),
        );

  Widget buildSpbPinnedFolderTree(Widget Function(double) buildTree) =>
      LayoutBuilder(
        builder: (context, constraints) => buildTree(
            max(0.0, constraints.maxWidth - WorkspaceGeometry.treeScrollbar)),
      );

  Widget buildSpbTreeViewport(Widget Function(double overflow) buildTree) {
    final narrowAndroid = spbNarrowAndroid;
    final wideAndroid = spbWideAndroid;
    final desktopFolderLayout =
        defaultTargetPlatform == TargetPlatform.windows ||
            defaultTargetPlatform == TargetPlatform.linux;
    // Measure complete names so horizontal scrolling never changes the data.
    double contentWidth = 0;
    void measure(
      String label,
      int depth, {
      double trailing = 0,
      TextStyle style = WorkspaceGeometry.bodyStyle,
    }) {
      final painter = TextPainter(
        text: TextSpan(
          text: label,
          style: DefaultTextStyle.of(context).style.merge(style),
        ),
        textDirection: Directionality.of(context),
        textScaler: MediaQuery.textScalerOf(context),
        maxLines: 1,
      )..layout();
      contentWidth = max(
        contentWidth,
        46 +
            depth * WorkspaceGeometry.treeIndent +
            painter.width +
            trailing +
            8,
      );
      painter.dispose();
    }

    if (iconLibraryOpen) {
      for (final kind in IconCatalogKind.values) {
        measure(kind.label, 0, trailing: 40, style: spbIconCatalogStyle);
      }
    } else if (mobileTemplatesOpen) {
      for (final folder in spbTemplateFolderNames) {
        measure(folder, 0, trailing: 40, style: spbTreeFolderStyle);
      }
      for (final template in templates) {
        measure(
          templateLabelInFolder(template.name, spbTemplateFolderFor(template)),
          1,
          style: spbTemplateTreeStyle,
        );
      }
    } else {
      for (final path in categoryPaths) {
        final parts = categoryParts(path);
        if (parts.isNotEmpty) {
          measure(
            parts.last,
            parts.length - 1,
            trailing: narrowAndroid || wideAndroid
                ? WorkspaceGeometry.androidListSmallIcon * 0.15
                : 0,
            style: narrowAndroid || wideAndroid
                ? WorkspaceGeometry.androidTreeFolderStyle
                : desktopFolderLayout
                    ? spbTreeDesktopFolderStyle
                    : WorkspaceGeometry.folderStyle,
          );
        }
      }
      for (final item in filteredItems()) {
        measure(
          item.title,
          categoryParts(item.category).length,
          style: narrowAndroid
              ? WorkspaceGeometry.narrowSideItemNameStyle
              : wideAndroid
                  ? WorkspaceGeometry.wideAndroidSideItemNameStyle
                  : desktopFolderLayout
                      ? WorkspaceGeometry.desktopCardNameStyle
                      : WorkspaceGeometry.itemNameStyle,
        );
      }
      measure(selectedVaultTitle, 0);
    }
    return wrapSpbLeftContextMenu(LayoutBuilder(
      builder: (context, constraints) => ListTileTheme(
        data: const ListTileThemeData(
          minLeadingWidth: 31,
          horizontalTitleGap: 5,
          minVerticalPadding: 0,
          visualDensity: VisualDensity.standard,
        ),
        child: Padding(
          padding:
              const EdgeInsets.only(right: WorkspaceGeometry.treeScrollbar),
          child: Scrollbar(
            key: const Key('spbTreeHorizontalScrollbar'),
            controller: spbTreeHorizontalScrollController,
            thumbVisibility: true,
            trackVisibility: true,
            interactive: true,
            thickness: WorkspaceGeometry.treeHorizontalScrollbar,
            notificationPredicate: (notification) =>
                notification.metrics.axis == Axis.horizontal,
            child: SingleChildScrollView(
              controller: spbTreeHorizontalScrollController,
              scrollDirection: Axis.horizontal,
              child: Padding(
                padding: const EdgeInsets.only(
                  bottom: WorkspaceGeometry.treeHorizontalScrollbar,
                ),
                child: SizedBox(
                  width: max(
                    constraints.maxWidth - WorkspaceGeometry.treeScrollbar,
                    contentWidth,
                  ),
                  height: max(
                    0,
                    constraints.maxHeight -
                        WorkspaceGeometry.treeHorizontalScrollbar,
                  ),
                  child: buildTree(max(
                    0,
                    contentWidth -
                        (constraints.maxWidth -
                            WorkspaceGeometry.treeScrollbar),
                  )),
                ),
              ),
            ),
          ),
        ),
      ),
    ));
  }

  Widget buildSpbTreeBody({
    bool compactRows = false,
    bool showWalletRoot = true,
    bool showFolderCounts = false,
    ScrollController? scrollController,
  }) {
    final query = searchController.text.trim();
    final root = buildCategoryTree(
      filteredItems(),
      includeAllCategories: query.isEmpty,
      additionalPaths: query.isEmpty ? const [] : spbMatchingFolderPaths(query),
    );
    Widget tree(double overflow) => ListView(
          controller: scrollController,
          padding:
              const EdgeInsets.only(top: WorkspaceGeometry.treeTop, bottom: 12),
          children: [
            if (showWalletRoot)
              Theme(
                data: Theme.of(context).copyWith(
                  dividerColor: Colors.transparent,
                  splashColor: Colors.transparent,
                ),
                child: ExpansionTile(
                  initiallyExpanded: true,
                  onExpansionChanged: (expanded) => setState(() {
                    rootTreeExpanded = expanded;
                    if (expanded) {
                      selectedCategoryPath = '';
                      selectedCategoryId = null;
                    }
                  }),
                  minTileHeight: WorkspaceGeometry.rowHeight,
                  tilePadding: const EdgeInsets.only(left: 10),
                  childrenPadding: EdgeInsets.zero,
                  trailing: const SizedBox.shrink(),
                  leading: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      spbResourceIcon(
                          'icon_wallets_small.png', WorkspaceGeometry.smallIcon)
                    ],
                  ),
                  title: buildSpbCategoryDropTarget(
                    categoryPath: '',
                    child: GestureDetector(
                      key: const Key('spbWalletRoot'),
                      onTap: () => openSpbFolder(''),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 5,
                          vertical: 3,
                        ),
                        decoration: selectedCategoryPath.isEmpty
                            ? const BoxDecoration(
                                gradient: LinearGradient(
                                  colors: [
                                    Color(0xffc9e5f8),
                                    Color(0xffeef8ff)
                                  ],
                                ),
                              )
                            : null,
                        child: Text(
                          selectedVaultTitle,
                          style: const TextStyle(
                            fontSize: WorkspaceGeometry.fontSize,
                            fontWeight: FontWeight.normal,
                            fontStyle: FontStyle.italic,
                            decoration: TextDecoration.underline,
                          ),
                        ),
                      ),
                    ),
                  ),
                  children: buildSpbTreeChildren(root, 0),
                ),
              ),
            if (!showWalletRoot)
              ...buildSpbTreeChildren(
                root,
                0,
                compactRows: compactRows,
                folderCountOverflow: showFolderCounts ? overflow : null,
              ),
          ],
        );
    return buildSpbTreeViewport(tree);
  }

  List<Widget> buildSpbTreeChildren(
    CategoryTreeNode node,
    int depth, {
    bool compactRows = false,
    double? folderCountOverflow,
  }) {
    final narrowAndroid = spbNarrowAndroid;
    final wideAndroid = spbWideAndroid;
    final androidLayout = narrowAndroid || wideAndroid;
    final desktopFolderLayout =
        defaultTargetPlatform == TargetPlatform.windows ||
            defaultTargetPlatform == TargetPlatform.linux;
    final folderRowHeight =
        spbTreeFolderRowHeight + WorkspaceGeometry.treeRowExtraSpacing;
    final treeIconSize = spbEntryTreeIconSize;
    final expansionSize = androidLayout
        ? WorkspaceGeometry.androidListExpansionSize
        : desktopFolderLayout
            ? WorkspaceGeometry.desktopFolderExpansionSize
            : WorkspaceGeometry.expansionSize;
    final folderStyle = spbTreeFolderStyle;
    final folderStrut = spbTreeFolderStrut;
    final itemStyle = spbEntryTreeStyle;
    final itemStrut = spbEntryTreeStrut;
    final result = <Widget>[];
    Widget folderLeading(Widget child) =>
        folderCountOverflow == null ? child : pinSpbTreeHeader(child);

    Widget folderTitle(CategoryTreeNode folder, Widget title) {
      if (folderCountOverflow == null) return title;
      return LayoutBuilder(
        builder: (context, constraints) => pinSpbTreeHeader(Align(
          alignment: Alignment.centerLeft,
          child: SizedBox(
            width: max(0, constraints.maxWidth - folderCountOverflow),
            child: Row(
              children: [
                Expanded(child: title),
                const SizedBox(width: 5),
                Text(
                  '${folder.subtreeCardCount + folder.children.length}',
                  key: ValueKey('spbTreeFolderCount-${folder.path}'),
                  style: workspaceCountStyle,
                ),
              ],
            ),
          ),
        )),
      );
    }

    final folders = node.children.values.toList()
      ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    for (final folder in folders) {
      result.add(
        Padding(
          padding: EdgeInsets.only(
            left: depth == 0 ? 0 : WorkspaceGeometry.treeIndent,
          ),
          child: GestureDetector(
            key: ValueKey('spbTreeFolder-${folder.path}'),
            onSecondaryTapDown: (details) =>
                showSpbFolderMenu(folder, details.globalPosition),
            onLongPressStart: (details) =>
                showSpbFolderMenu(folder, details.globalPosition),
            child: Theme(
              data:
                  Theme.of(context).copyWith(dividerColor: Colors.transparent),
              child: ExpansionTile(
                dense: true,
                shape: const Border(),
                collapsedShape: const Border(),
                initiallyExpanded: expandedCategoryPaths.contains(folder.path),
                onExpansionChanged: (expanded) {
                  setState(() {
                    if (expanded) {
                      expandedCategoryPaths.add(folder.path);
                      selectedCategoryPath = folder.path;
                      selectedCategoryId = folder.id;
                    } else {
                      expandedCategoryPaths.remove(folder.path);
                    }
                  });
                },
                visualDensity: VisualDensity.standard,
                minTileHeight: folderRowHeight,
                tilePadding: EdgeInsets.only(
                  left: 10,
                  right: folderCountOverflow == null ? 2 : 8,
                ),
                childrenPadding: EdgeInsets.zero,
                showTrailingIcon: folderCountOverflow == null,
                trailing: folderCountOverflow == null
                    ? const SizedBox.shrink()
                    : null,
                leading: folderLeading(SizedBox(
                  width: androidLayout
                      ? 38.75 + WorkspaceGeometry.androidListSmallIcon * 0.15
                      : desktopFolderLayout
                          ? 39.12 + WorkspaceGeometry.desktopTreeIcon * 0.15
                          : 31,
                  height: folderRowHeight,
                  child: Row(
                    key: ValueKey('spbTreeFolderIconRow-${folder.path}'),
                    children: [
                      if (folder.children.isNotEmpty || folder.cards.isNotEmpty)
                        spbExpansionMark(
                          expandedCategoryPaths.contains(folder.path),
                          dimension: expansionSize,
                        )
                      else
                        SizedBox(width: expansionSize),
                      SizedBox(
                        width: androidLayout
                            ? 7.5
                            : desktopFolderLayout
                                ? 7.2
                                : 6,
                      ),
                      spbSizedDataIcon(
                        folder.iconId ??
                            defaultIconForCategoryPath(folder.path),
                        treeIconSize,
                        fallbackColor: skinTokens.isRetro
                            ? categoryPictogramColor(folder.colorId)
                            : skinTileForFolder(folder.colorId).icon,
                      ),
                    ],
                  ),
                )),
                title: folderTitle(
                    folder,
                    buildSpbCategoryDropTarget(
                      categoryPath: folder.path,
                      child: buildSpbFolderDraggable(
                        folder: folder,
                        enabled: spbWideMultiSelectEnabled,
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTap: () => openSpbFolder(folder.path),
                          child: CustomPaint(
                            key: ValueKey(
                                'spbTreeFolderHighlight-${folder.path}'),
                            painter: selectedCategoryPath == folder.path
                                ? SpbFolderHighlightPainter(
                                    folderRowHeight,
                                    modernColor: skinTokens.isRetro
                                        ? null
                                        : skinTokens.selection,
                                  )
                                : null,
                            child: Text(
                              folder.name,
                              maxLines: 1,
                              softWrap: false,
                              overflow: folderCountOverflow == null
                                  ? TextOverflow.visible
                                  : TextOverflow.ellipsis,
                              strutStyle: folderStrut,
                              style: !skinTokens.isRetro &&
                                      selectedCategoryPath == folder.path
                                  ? folderStyle.copyWith(
                                      color: skinTokens.onSelection,
                                      fontWeight: FontWeight.w600,
                                    )
                                  : folderStyle,
                            ),
                          ),
                        ),
                      ),
                    )),
                children: buildSpbTreeChildren(
                  folder,
                  depth + 1,
                  compactRows: compactRows,
                  folderCountOverflow: folderCountOverflow,
                ),
              ),
            ),
          ),
        ),
      );
    }
    final cards = [...node.cards]
      ..sort((a, b) => a.title.toLowerCase().compareTo(b.title.toLowerCase()));
    for (final item in cards) {
      final template = templateFor(item.templateId);
      result.add(
        Padding(
          padding: EdgeInsets.only(
            left: 25 + (depth == 0 ? 0 : WorkspaceGeometry.treeIndent),
          ),
          child: GestureDetector(
            key: ValueKey('spbTreeCard-${item.id}'),
            onSecondaryTapDown: (details) =>
                showSpbCardMenu(item, details.globalPosition),
            onLongPressStart: (details) =>
                showSpbCardMenu(item, details.globalPosition),
            child: ListTile(
              selected: selectedItemIds.contains(item.id) ||
                  selectedItemId == item.id,
              selectedTileColor: skinTokens.isRetro
                  ? const Color(0xffcfe9fb)
                  : skinTokens.selection,
              selectedColor: skinTokens.isRetro ? null : skinTokens.onSelection,
              shape: skinTokens.isRetro
                  ? null
                  : RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(8),
                    ),
              dense: true,
              visualDensity: VisualDensity.standard,
              minTileHeight: folderRowHeight,
              minVerticalPadding: 0,
              minLeadingWidth: treeIconSize,
              horizontalTitleGap: 5,
              contentPadding: EdgeInsets.zero,
              leading: spbCardIconWithAttachmentMark(
                item: item,
                template: template,
                dimension: treeIconSize * WorkspaceGeometry.treeCardIconScale,
                attachmentMarkKey:
                    ValueKey('treeCardAttachmentArrow-${item.id}'),
              ),
              title: Text(
                item.title,
                maxLines: 1,
                softWrap: false,
                overflow: TextOverflow.visible,
                strutStyle: itemStrut,
                style: itemStyle,
              ),
              onTap: () => selectSpbCardFromPrimaryClick(item),
            ),
          ),
        ),
      );
    }
    return result;
  }

  bool get spbWideMultiSelectEnabled => MediaQuery.sizeOf(context).width >= 700;

  bool get spbNarrowAndroid =>
      defaultTargetPlatform == TargetPlatform.android &&
      MediaQuery.sizeOf(context).width < 700;

  bool get spbWideAndroid =>
      defaultTargetPlatform == TargetPlatform.android &&
      MediaQuery.sizeOf(context).width >= 700;

  bool get spbDesktopLayout =>
      defaultTargetPlatform == TargetPlatform.windows ||
      defaultTargetPlatform == TargetPlatform.linux;

  bool get spbAppleWorkspaceSizing =>
      defaultTargetPlatform == TargetPlatform.iOS ||
      defaultTargetPlatform == TargetPlatform.macOS;

  double get spbAppleTopScale => spbAppleWorkspaceSizing ? 1.25 : 1;

  double get spbAppleTemplateBottomFontScale =>
      spbAppleWorkspaceSizing ? 1.20 : 1;

  TextStyle scaleSpbTextStyle(TextStyle style, double scale) =>
      scale == 1 || style.fontSize == null
          ? style
          : style.copyWith(fontSize: style.fontSize! * scale);

  StrutStyle scaleSpbStrutStyle(StrutStyle style, double scale) =>
      scale == 1 || style.fontSize == null
          ? style
          : StrutStyle(
              fontSize: style.fontSize! * scale,
              height: style.height,
              leading: style.leading,
              fontWeight: style.fontWeight,
              fontStyle: style.fontStyle,
              forceStrutHeight: style.forceStrutHeight,
            );

  TextStyle get spbTreeDesktopFolderStyle =>
      WorkspaceGeometry.desktopFolderStyle.copyWith(
          fontSize: WorkspaceGeometry.desktopFolderStyle.fontSize! * 1.15);

  double get spbTreeFolderRowHeight =>
      max(spbEntryRowHeight, spbEntryTreeIconSize);

  TextStyle get spbTreeFolderStyle => spbNarrowAndroid || spbWideAndroid
      ? WorkspaceGeometry.androidTreeFolderStyle
      : spbDesktopLayout
          ? spbTreeDesktopFolderStyle
          : WorkspaceGeometry.folderStyle;

  StrutStyle get spbTreeFolderStrut => spbNarrowAndroid || spbWideAndroid
      ? WorkspaceGeometry.androidTreeFolderStrut
      : spbDesktopLayout
          ? spbTreeDesktopFolderStrut
          : WorkspaceGeometry.bodyStrut;

  /// Icon folder names in the left panel are smaller than card folders.
  TextStyle get spbIconCatalogStyle => spbTreeFolderStyle.copyWith(
        fontSize: spbTreeFolderStyle.fontSize! * 0.85,
      );

  StrutStyle get spbIconCatalogStrut => StrutStyle(
        fontSize: spbIconCatalogStyle.fontSize,
        height: spbTreeFolderStrut.height,
        forceStrutHeight: true,
      );

  double get spbIconCatalogIconSize =>
      spbEntryTreeIconSize * 1.2 * spbAppleTopScale;

  TextStyle get spbIconCatalogLabelStyle =>
      scaleSpbTextStyle(spbIconCatalogStyle, spbAppleTopScale);

  StrutStyle get spbIconCatalogLabelStrut =>
      scaleSpbStrutStyle(spbIconCatalogStrut, spbAppleTopScale);

  StrutStyle get spbTreeDesktopFolderStrut => StrutStyle(
        fontSize: spbTreeDesktopFolderStyle.fontSize,
        height: WorkspaceGeometry.desktopFolderStrut.height,
        forceStrutHeight: true,
      );

  TextStyle get spbTemplateTreeStyle => spbEntryTreeStyle.copyWith(
        fontSize: spbEntryTreeStyle.fontSize! * 1.15,
      );

  StrutStyle get spbTemplateTreeStrut => StrutStyle(
        fontSize: spbEntryTreeStrut.fontSize! * 1.15,
        height: spbEntryTreeStrut.height,
        forceStrutHeight: true,
      );

  double get spbTemplateTreeIconSize => spbEntryTreeIconSize * spbAppleTopScale;

  TextStyle get spbTemplateTreeLabelStyle =>
      scaleSpbTextStyle(spbTemplateTreeStyle, spbAppleTopScale);

  StrutStyle get spbTemplateTreeLabelStrut =>
      scaleSpbStrutStyle(spbTemplateTreeStrut, spbAppleTopScale);

  TextStyle get spbTemplateFolderLabelStyle =>
      scaleSpbTextStyle(spbTreeFolderStyle, spbAppleTopScale);

  StrutStyle get spbTemplateFolderLabelStrut =>
      scaleSpbStrutStyle(spbTreeFolderStrut, spbAppleTopScale);

  double get spbEntryRowHeight => spbNarrowAndroid || spbWideAndroid
      ? WorkspaceGeometry.androidListRowHeight
      : spbDesktopLayout
          ? WorkspaceGeometry.desktopFolderRowHeight
          : WorkspaceGeometry.rowHeight;

  double get spbEntryTreeIconSize => spbNarrowAndroid || spbWideAndroid
      ? WorkspaceGeometry.androidListSmallIcon * 1.15
      : spbDesktopLayout
          ? WorkspaceGeometry.desktopTreeIcon * 1.15
          : WorkspaceGeometry.smallIcon;

  TextStyle get spbEntryTreeStyle => spbNarrowAndroid
      ? WorkspaceGeometry.narrowSideItemNameStyle
      : spbWideAndroid
          ? WorkspaceGeometry.wideAndroidSideItemNameStyle
          : spbDesktopLayout
              ? WorkspaceGeometry.desktopCardNameStyle
              : WorkspaceGeometry.itemNameStyle;

  StrutStyle get spbEntryTreeStrut => spbNarrowAndroid
      ? WorkspaceGeometry.narrowSideItemNameStrut
      : spbWideAndroid
          ? WorkspaceGeometry.wideAndroidSideItemNameStrut
          : spbDesktopLayout
              ? WorkspaceGeometry.desktopCardNameStrut
              : WorkspaceGeometry.itemNameStrut;

  double get spbEntryGridIconSize => spbNarrowAndroid
      ? WorkspaceGeometry.narrowGridIcon
      : spbWideAndroid
          ? WorkspaceGeometry.wideAndroidGridIcon
          : spbDesktopLayout
              ? WorkspaceGeometry.desktopCenterIcon
              : WorkspaceGeometry.largeIcon;

  double get spbEntryGridHeight => spbNarrowAndroid
      ? WorkspaceGeometry.narrowGridCell
      : spbWideAndroid
          ? WorkspaceGeometry.wideAndroidGridCell
          : WorkspaceGeometry.gridCell;

  double get spbEntryGridLabelHeight => spbNarrowAndroid
      ? WorkspaceGeometry.narrowLabelHeight
      : spbWideAndroid
          ? WorkspaceGeometry.wideAndroidLabelHeight
          : WorkspaceGeometry.labelHeight;

  double get spbTemplateGridIconSize => spbEntryGridIconSize * spbAppleTopScale;

  double get spbTemplateGridCellSize => spbEntryGridHeight * spbAppleTopScale;

  double get spbTemplateGridLabelHeight =>
      spbEntryGridLabelHeight * spbAppleTemplateBottomFontScale;

  SliverGridDelegate get spbTemplateGridDelegate => spbAppleWorkspaceSizing
      ? WorkspaceGridDelegate(cell: spbTemplateGridCellSize)
      : spbEntryGridDelegate;

  double spbEntryGridLabelWidth(double availableWidth) => spbNarrowAndroid
      ? max(1, availableWidth - 8)
      : spbWideAndroid
          ? WorkspaceGeometry.wideAndroidLabelWidth
          : WorkspaceGeometry.labelWidth;

  SliverGridDelegate get spbEntryGridDelegate => spbNarrowAndroid
      ? const NarrowAndroidGridDelegate()
      : spbWideAndroid
          ? const WideAndroidGridDelegate()
          : spbDesktopLayout
              ? const DesktopCardGridDelegate()
              : const WorkspaceGridDelegate();

  double get spbEntryHeadingFontSize =>
      WorkspaceGeometry.headingFontSize +
      (spbNarrowAndroid
          ? WorkspaceGeometry.narrowCenterFontIncrease
          : spbWideAndroid
              ? WorkspaceGeometry.wideAndroidCenterFontIncrease
              : 0);

  GlobalKey spbGridEntryKey(String id) =>
      spbGridEntryKeys.putIfAbsent(id, GlobalKey.new);

  Rect? spbGlobalRectForKey(GlobalKey key) {
    return activeGlobalRectForKey(key);
  }

  void beginSpbCardMarquee(PointerDownEvent event) {
    if (spbWideMultiSelectEnabled && event.kind == PointerDeviceKind.mouse) {
      spbCentralWorkspaceFocusNode.requestFocus();
    }
    if (!spbWideMultiSelectEnabled ||
        event.kind != PointerDeviceKind.mouse ||
        event.buttons != kPrimaryMouseButton) {
      return;
    }
    final startedOnEntry = spbGridEntryKeys.values.any(
      (key) => spbGlobalRectForKey(key)?.contains(event.position) ?? false,
    );
    if (startedOnEntry) return;
    setState(() {
      spbCardMarqueeStartGlobal = event.position;
      spbCardMarqueeCurrentGlobal = event.position;
      spbCardMarqueeBaseSelection
        ..clear()
        ..addAll(HardwareKeyboard.instance.isControlPressed
            ? selectedItemIds
            : const <String>{});
      selectedItemIds
        ..clear()
        ..addAll(spbCardMarqueeBaseSelection);
      selectedItemId = selectedItemIds.firstOrNull;
    });
  }

  void updateSpbCardMarquee(PointerMoveEvent event, List<SecretItem> cards) {
    final start = spbCardMarqueeStartGlobal;
    if (start == null || event.buttons & kPrimaryMouseButton == 0) return;
    final selectionRect = Rect.fromPoints(start, event.position);
    final selectedByMarquee = <String>{
      for (final card in cards)
        if (spbGlobalRectForKey(spbGridEntryKey('card:${card.id}'))
                ?.overlaps(selectionRect) ??
            false)
          card.id,
    };
    setState(() {
      spbCardMarqueeCurrentGlobal = event.position;
      selectedItemIds
        ..clear()
        ..addAll(spbCardMarqueeBaseSelection)
        ..addAll(selectedByMarquee);
      selectedItemId = selectedItemIds.firstOrNull;
    });
  }

  void endSpbCardMarquee(PointerEvent event) {
    if (spbCardMarqueeStartGlobal == null) return;
    setState(() {
      spbCardMarqueeStartGlobal = null;
      spbCardMarqueeCurrentGlobal = null;
      spbCardMarqueeBaseSelection.clear();
    });
  }

  Widget buildSpbCardMarqueeWorkspace({
    required List<SecretItem> cards,
    required Widget child,
  }) {
    final start = spbCardMarqueeStartGlobal;
    final current = spbCardMarqueeCurrentGlobal;
    Rect? localRect;
    final workspace = activeRenderBoxForKey(spbCardMarqueeWorkspaceKey);
    if (start != null && current != null && workspace != null) {
      localRect = Rect.fromPoints(
        workspace.globalToLocal(start),
        workspace.globalToLocal(current),
      );
    }
    return Listener(
      onPointerDown: beginSpbCardMarquee,
      onPointerMove: (event) => updateSpbCardMarquee(event, cards),
      onPointerUp: endSpbCardMarquee,
      onPointerCancel: endSpbCardMarquee,
      child: Stack(
        key: spbCardMarqueeWorkspaceKey,
        fit: StackFit.expand,
        children: [
          child,
          if (localRect != null)
            Positioned.fromRect(
              rect: localRect,
              child: IgnorePointer(
                child: DecoratedBox(
                  key: const Key('spbCardMarquee'),
                  decoration: BoxDecoration(
                    color: const Color(0x33367ca8),
                    border: Border.all(color: const Color(0xff367ca8)),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  void selectSpbCardFromPrimaryClick(
    SecretItem item, {
    bool? controlPressed,
  }) {
    if (spbWideMultiSelectEnabled &&
        (controlPressed ?? HardwareKeyboard.instance.isControlPressed)) {
      setState(() {
        if (!selectedItemIds.add(item.id)) selectedItemIds.remove(item.id);
        selectedItemId = selectedItemIds.contains(item.id)
            ? item.id
            : selectedItemIds.firstOrNull;
      });
      return;
    }
    setState(() {
      selectedItemIds
        ..clear()
        ..add(item.id);
      selectedItemId = item.id;
    });
    unawaited(openCardPreviewDialog(item));
  }

  List<SecretItem> selectedSpbCardsForKeyboardDelete() {
    final selectedIds = selectedItemIds.isNotEmpty
        ? selectedItemIds
        : {if (selectedItemId != null) selectedItemId!};
    return [
      for (final item in items)
        if (selectedIds.contains(item.id)) item,
    ];
  }

  KeyEventResult handleSpbCentralWorkspaceKeyEvent(
    FocusNode node,
    KeyEvent event,
  ) {
    if (event.logicalKey != LogicalKeyboardKey.delete) {
      return KeyEventResult.ignored;
    }
    if (event is KeyRepeatEvent) return KeyEventResult.handled;
    if (event is! KeyDownEvent ||
        !spbWideMultiSelectEnabled ||
        spbContextMenuOpen ||
        ModalRoute.of(context)?.isCurrent != true) {
      return KeyEventResult.ignored;
    }
    if (iconLibraryOpen) {
      final iconId = selectedManagedIconId;
      if (iconId == null) return KeyEventResult.ignored;
      unawaited(deleteManagedIconWithConfirmation(iconId));
      return KeyEventResult.handled;
    }
    if (mobileTemplatesOpen) return KeyEventResult.ignored;
    final selectedCards = selectedSpbCardsForKeyboardDelete();
    if (selectedCards.isEmpty) return KeyEventResult.ignored;
    if (selectedCards.length == 1) {
      unawaited(deleteItemWithConfirmation(selectedCards.single));
    } else {
      unawaited(deleteSpbCardsWithConfirmation(selectedCards));
    }
    return KeyEventResult.handled;
  }

  void selectSpbTemplateFromPrimaryClick(
    CardTemplate template, {
    bool? controlPressed,
  }) {
    setState(() {
      if (spbWideMultiSelectEnabled &&
          (controlPressed ?? HardwareKeyboard.instance.isControlPressed)) {
        if (!selectedTemplateIds.add(template.id)) {
          selectedTemplateIds.remove(template.id);
        }
        selectedTemplateId = selectedTemplateIds.contains(template.id)
            ? template.id
            : selectedTemplateIds.firstOrNull;
      } else {
        selectedTemplateIds
          ..clear()
          ..add(template.id);
        selectedTemplateId = template.id;
      }
    });
  }

  List<SecretItem> selectedSpbCardsForAction(SecretItem anchor) {
    if (!spbWideMultiSelectEnabled || !selectedItemIds.contains(anchor.id)) {
      return [anchor];
    }
    return [
      for (final item in items)
        if (selectedItemIds.contains(item.id)) item,
    ];
  }

  List<CardTemplate> selectedSpbTemplatesForAction(CardTemplate anchor) {
    if (!spbWideMultiSelectEnabled ||
        !selectedTemplateIds.contains(anchor.id)) {
      return [anchor];
    }
    return [
      for (final template in templates)
        if (selectedTemplateIds.contains(template.id)) template,
    ];
  }

  String managedIconLabel(String iconId) {
    for (final icon in templateIcons) {
      if (icon.id == iconId) return icon.label;
    }
    final rawName = iconId.split('/').last;
    final decodedName = iconId.startsWith(userThirdPartyIconPrefix)
        ? rawName
        : decodeUriComponentOrOriginal(rawName);
    return decodedName.replaceFirst(RegExp(r'\.[^.]+$'), '');
  }

  Widget managedIconWidget(String iconId, double size) {
    final bytes = brandIconPngs[iconId] ?? thirdPartyIconPngs[iconId];
    if (bytes != null) {
      return Image.memory(
        bytes,
        width: size,
        height: size,
        fit: BoxFit.contain,
        filterQuality: FilterQuality.medium,
        errorBuilder: (_, __, ___) =>
            Icon(Icons.broken_image_outlined, size: size),
      );
    }
    return spbSizedDataIcon(
      managedIconPreviewId(iconId),
      size,
      fallbackColor: skinTokens.isRetro
          ? const Color(0xff6f7f89)
          : skinTokens.onSurfaceVariant,
    );
  }

  String managedIconPreviewId(String iconId) {
    if (!iconId.startsWith('spb://')) return iconId;
    final preferred = spbIconIdForDrawableDirectory(
      iconId,
      managedSpbPreviewDrawableDirectory,
    );
    return spbBundledIconPngs.containsKey(preferred) ? preferred : iconId;
  }

  void selectManagedIconCatalog(IconCatalogKind kind) {
    final size = MediaQuery.sizeOf(context);
    final mobile = defaultTargetPlatform == TargetPlatform.android
        ? size.height >= size.width
        : size.width < 700;
    setState(() {
      selectedIconCatalog = kind;
      selectedManagedIconId = null;
      if (mobile) mobilePane = 1;
    });
  }

  Widget buildSpbIconCatalogTree({
    bool compactRows = false,
    double? fixedFolderRowWidth,
    ScrollController? scrollController,
  }) {
    final iconSize = spbIconCatalogIconSize;
    final labelStyle = spbIconCatalogLabelStyle;
    final labelStrut = spbIconCatalogLabelStrut;
    final rowHeight = max(spbTreeFolderRowHeight * 1.25 * 1.2, iconSize);
    final tree = ListView(
      controller: scrollController,
      padding: const EdgeInsets.only(top: WorkspaceGeometry.treeTop, bottom: 8),
      children: [
        for (final kind in IconCatalogKind.values)
          pinSpbTreeRow(
            fixedFolderRowWidth,
            DragTarget<ManagedIconDragData>(
              key: ValueKey('spbIconCatalog-${kind.storageKey}'),
              onWillAcceptWithDetails: (details) =>
                  managedIconCatalogFor(details.data.iconId) != kind,
              onAcceptWithDetails: (details) =>
                  unawaited(moveManagedIconTo(details.data.iconId, kind)),
              builder: (context, candidates, rejected) => Material(
                color: skinTokens.isRetro
                    ? (candidates.isNotEmpty
                        ? const Color(0xffcce9cf)
                        : selectedIconCatalog == kind
                            ? const Color(0xffdbeaf5)
                            : Colors.transparent)
                    : candidates.isNotEmpty
                        ? skinTokens.primary.withValues(alpha: 0.10)
                        : selectedIconCatalog == kind
                            ? skinTokens.selection
                            : Colors.transparent,
                shape: skinTokens.isRetro
                    ? null
                    : RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(8),
                      ),
                child: GestureDetector(
                    onSecondaryTapDown: kind.isCustom
                        ? (details) =>
                            showIconFolderMenu(kind, details.globalPosition)
                        : null,
                    onLongPressStart: kind.isCustom
                        ? (details) =>
                            showIconFolderMenu(kind, details.globalPosition)
                        : null,
                    child: ListTile(
                      dense: true,
                      minTileHeight: rowHeight,
                      minLeadingWidth: iconSize,
                      horizontalTitleGap: 5,
                      contentPadding: EdgeInsets.only(
                        left: 25,
                        right: fixedFolderRowWidth == null ? 0 : 8,
                      ),
                      visualDensity: VisualDensity.standard,
                      leading: SizedBox(
                        width: iconSize,
                        height: rowHeight,
                        child: Center(
                            child: buildSpbIconCatalogIcon(kind, iconSize)),
                      ),
                      title: Text(
                        kind.label,
                        style: labelStyle,
                        strutStyle: labelStrut,
                        maxLines: 1,
                        softWrap: false,
                        overflow: fixedFolderRowWidth == null
                            ? TextOverflow.visible
                            : TextOverflow.ellipsis,
                      ),
                      trailing: iconLibraryLoading
                          ? const SizedBox.square(
                              dimension: 16,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : Text(
                              '${managedIconIdsFor(kind).length}',
                              style: workspaceCountStyle,
                            ),
                      onTap: () => selectManagedIconCatalog(kind),
                    )),
              ),
            ),
          ),
      ],
    );
    return buildSpbTreeViewport((_) => tree);
  }

  Widget buildSpbIconCatalogIcon(IconCatalogKind kind, double size) {
    return iconCatalogFolderImage(kind, size);
  }

  Future<void> editIconFolder([IconCatalogKind? folder]) async {
    await loadManagedIconLibrary();
    if (!mounted) return;
    await showVaultEditor<_CategoryEditorDraft, _CategoryEditorDialogState>(
      builder: (_, key) => CategoryEditorDialog(
        key: key,
        editing: folder != null,
        initialName: folder?.label ?? '',
        initialIconId: folder?.iconId ?? 'folder',
        initialColorId: folder?.colorId ?? 'template_white',
      ),
      draft: (editor) => editor.buildDraft(),
      persist: (result) => saveIconFolder(folder, result),
    );
  }

  Future<bool> saveIconFolder(
    IconCatalogKind? folder,
    _CategoryEditorDraft result,
  ) async {
    if (result.name == '__delete__') {
      if (folder != null) await deleteIconFolder(folder);
      return true;
    }
    final updated = IconCatalogKind(
      folder?.storageKey ?? 'custom-${SpbWalletDatabase.makeId()}',
      result.name,
      iconId: result.iconId,
      colorId: result.colorId,
    );
    final previous = [...customIconCatalogs];
    customIconCatalogs = [
      for (final item in customIconCatalogs)
        if (item != folder) item,
      updated,
    ];
    try {
      await saveManagedIconLibraryState();
      if (mounted) setState(() => selectedIconCatalog = updated);
      return true;
    } catch (error) {
      customIconCatalogs = previous;
      if (mounted) {
        showSpbOperationMessage('Не удалось сохранить папку: $error');
      }
      return false;
    }
  }

  Future<void> deleteIconFolder(IconCatalogKind folder) async {
    final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
                title: Text('Удалить папку «${folder.label}»?'),
                content: const Text(
                    'Иконки сохранятся и вернутся в исходные разделы.'),
                actions: [
                  TextButton(
                      onPressed: () => Navigator.pop(context, false),
                      child: const Text('Отмена')),
                  TextButton(
                      onPressed: () => Navigator.pop(context, true),
                      child: const Text('Удалить')),
                ]));
    if (confirmed != true || !mounted) return;
    final folders = [...customIconCatalogs];
    final locations = {...managedIconLocations};
    customIconCatalogs.removeWhere((item) => item == folder);
    managedIconLocations.removeWhere((_, target) => target == folder);
    try {
      await saveManagedIconLibraryState();
      if (mounted) {
        setState(() {
          selectedIconCatalog = IconCatalogKind.thirdParty;
        });
      }
    } catch (error) {
      customIconCatalogs = folders;
      managedIconLocations = locations;
      if (mounted) showSpbOperationMessage('Не удалось удалить папку: $error');
    }
  }

  Future<void> showIconFolderMenu(
      IconCatalogKind folder, Offset position) async {
    final action = await showSkinMenu<String>(
        context: context,
        position: RelativeRect.fromSize(
            Rect.fromLTWH(position.dx, position.dy, 0, 0),
            MediaQuery.sizeOf(context)),
        items: const [
          PopupMenuItem(
              value: 'edit',
              child: ContextMenuLabel('Редактировать папку',
                  icon: Icons.edit_outlined)),
          PopupMenuItem(
              value: 'delete',
              child: ContextMenuLabel('Удалить папку',
                  icon: Icons.delete_outline)),
        ]);
    if (!mounted) return;
    if (action == 'edit') await editIconFolder(folder);
    if (action == 'delete') await deleteIconFolder(folder);
  }

  Future<void> uploadManagedIcon() async {
    final picked = await pickUserIconFile(context);
    if (picked == null || !mounted) return;
    await addManagedIcon(
      picked.bytes,
      picked.fileName,
      selectedIconCatalog,
    );
  }

  Future<void> pasteManagedIcon() async {
    Uint8List? bytes;
    try {
      bytes = await windowChannel.invokeMethod<Uint8List>('readClipboardImage');
    } catch (_) {}
    if (!mounted) return;
    if (bytes == null || bytes.isEmpty) {
      showSpbOperationMessage('В буфере обмена нет изображения.');
      return;
    }
    final now = DateTime.now();
    String twoDigits(int value) => value.toString().padLeft(2, '0');
    await addManagedIcon(
      bytes,
      'paste-${now.year}-${twoDigits(now.month)}-${twoDigits(now.day)}-'
      '${twoDigits(now.hour)}-${twoDigits(now.minute)}.png',
      selectedIconCatalog,
    );
  }

  Future<void> addManagedIcon(
    Uint8List bytes,
    String fileName,
    IconCatalogKind target,
  ) async {
    try {
      final registration = await registerUserThirdPartyIcon(bytes, fileName);
      if (!registration.added) {
        final existingCatalog = managedIconCatalogFor(registration.iconId);
        showSpbOperationMessage(
          'Такая иконка уже есть в папке «${existingCatalog.label}».',
        );
        return;
      }
      hiddenManagedIconIds.remove(registration.iconId);
      if (target == defaultManagedIconCatalog(registration.iconId)) {
        managedIconLocations.remove(registration.iconId);
      } else {
        managedIconLocations[registration.iconId] = target;
      }
      await saveManagedIconLibraryState();
      if (!mounted) return;
      setState(() {
        selectedManagedIconId = registration.iconId;
        selectedIconCatalog = target;
      });
      showSpbOperationMessage(
        'Иконка добавлена в папку «${target.label}».',
      );
    } catch (error) {
      showSpbOperationMessage('Не удалось добавить иконку: $error');
    }
  }

  Future<void> moveManagedIconTo(
    String iconId,
    IconCatalogKind target,
  ) async {
    if (hiddenManagedIconIds.contains(iconId) ||
        managedIconCatalogFor(iconId) == target) {
      return;
    }
    final previousLocation = managedIconLocations[iconId];
    try {
      if (target == defaultManagedIconCatalog(iconId)) {
        managedIconLocations.remove(iconId);
      } else {
        managedIconLocations[iconId] = target;
      }
      await saveManagedIconLibraryState();
      if (!mounted) return;
      setState(() {
        selectedIconCatalog = target;
        selectedManagedIconId = iconId;
      });
      showSpbOperationMessage('Иконка перемещена в «${target.label}».');
    } catch (error) {
      if (previousLocation == null) {
        managedIconLocations.remove(iconId);
      } else {
        managedIconLocations[iconId] = previousLocation;
      }
      if (mounted) setState(() {});
      showSpbOperationMessage('Не удалось переместить иконку: $error');
    }
  }

  Future<void> moveSelectedManagedIcon() async {
    final iconId = selectedManagedIconId;
    if (iconId == null) {
      showSpbOperationMessage('Сначала выберите иконку.');
      return;
    }
    final current = managedIconCatalogFor(iconId);
    final target = await showDialog<IconCatalogKind>(
      context: context,
      builder: (dialogContext) => SimpleDialog(
        title: const Text('Переместить иконку'),
        children: [
          for (final kind in IconCatalogKind.values)
            if (kind != current)
              SimpleDialogOption(
                key: ValueKey('moveManagedIconTo-${kind.storageKey}'),
                onPressed: () => Navigator.pop(dialogContext, kind),
                child: ListTile(
                  leading: Icon(kind.icon),
                  title: Text(kind.label),
                ),
              ),
        ],
      ),
    );
    if (target != null && mounted) await moveManagedIconTo(iconId, target);
  }

  Future<void> deleteSelectedManagedIcon() async {
    final iconId = selectedManagedIconId;
    if (iconId == null) {
      showSpbOperationMessage('Сначала выберите иконку.');
      return;
    }
    await deleteManagedIconWithConfirmation(iconId);
  }

  Future<void> deleteManagedIconWithConfirmation(String iconId) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        shape: skinAlertShape(context, 0),
        title: const Text('Удалить иконку'),
        content: Text(
          'Иконка «${managedIconLabel(iconId)}» будет удалена из каталога.',
        ),
        actions: [
          SpbGradientActionButton(
            key: const Key('confirmDeleteManagedIconButton'),
            icon: Icons.check,
            tooltip: 'Удалить',
            colors: const [Color(0xff43a047), Color(0xff1b5e20)],
            onTap: () => Navigator.pop(dialogContext, true),
          ),
          const SizedBox(width: 8),
          SpbGradientActionButton(
            key: const Key('cancelDeleteManagedIconButton'),
            icon: Icons.close,
            tooltip: 'Отмена',
            colors: const [Color(0xffd32b31), Color(0xff7f0609)],
            onTap: () => Navigator.pop(dialogContext, false),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    try {
      if (iconId.startsWith(userThirdPartyIconPrefix)) {
        final storedFileName =
            iconId.substring(userThirdPartyIconPrefix.length);
        final decodedFileName = decodeUriComponentOrOriginal(storedFileName);
        final candidateNames = <String>[
          storedFileName,
          if (decodedFileName != storedFileName) decodedFileName,
        ];
        final directory = await userThirdPartyIconDirectory();
        for (final fileName in candidateNames) {
          if (fileName != thirdPartyIconFileName(fileName)) continue;
          final file = File(
            '${directory.path}${Platform.pathSeparator}$fileName',
          );
          if (await file.exists()) {
            await file.delete();
            break;
          }
        }
        thirdPartyIconPngs.remove(iconId);
        thirdPartyComparablePngs.remove(iconId);
        thirdPartyIconAssets = thirdPartyIconPngs.keys.toList(growable: false)
          ..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
        thirdPartyIconAssetsFuture = Future.value(thirdPartyIconAssets);
        managedIconLocations.remove(iconId);
        hiddenManagedIconIds.remove(iconId);
      } else {
        hiddenManagedIconIds.add(iconId);
        managedIconLocations.remove(iconId);
      }
      await saveManagedIconLibraryState();
      if (!mounted) return;
      setState(() => selectedManagedIconId = null);
      showSpbOperationMessage('Иконка удалена из каталога.');
    } catch (error) {
      showSpbOperationMessage('Не удалось удалить иконку: $error');
    }
  }

  Future<void> showManagedIconMenu(
    String iconId,
    Offset globalPosition,
  ) async {
    setState(() => selectedManagedIconId = iconId);
    final current = managedIconCatalogFor(iconId);
    final overlay = Overlay.of(context).context.findRenderObject() as RenderBox;
    spbContextMenuOpen = true;
    final selected = await showSkinMenu<String>(
      context: context,
      preferPopup: true,
      position: RelativeRect.fromRect(
        overlay.globalToLocal(globalPosition) & const Size(1, 1),
        Offset.zero & overlay.size,
      ),
      items: [
        ...spbIconCreationMenuItems,
        const PopupMenuDivider(),
        for (final kind in IconCatalogKind.values)
          if (kind != current)
            PopupMenuItem(
              value: 'move:${kind.storageKey}',
              child: ContextMenuLabel('Переместить в «${kind.label}»',
                  icon: Icons.drive_file_move_outline),
            ),
        const PopupMenuDivider(),
        const PopupMenuItem(
          key: Key('deleteManagedIconContextAction'),
          value: 'delete',
          child: ContextMenuLabel('Удалить', icon: Icons.delete_outline),
        ),
      ],
    );
    spbContextMenuOpen = false;
    if (!mounted || selected == null) return;
    if (selected == 'folder' || selected == 'upload' || selected == 'paste') {
      await runSpbIconCreationAction(selected);
      return;
    }
    if (selected == 'delete') {
      await deleteManagedIconWithConfirmation(iconId);
      return;
    }
    if (selected.startsWith('move:')) {
      final target = iconCatalogKindFromStorageKey(selected.substring(5));
      if (target != null) await moveManagedIconTo(iconId, target);
    }
  }

  bool get managedIconUsesCompactPickerFrame => true;

  double get managedIconPickerContentSize =>
      WorkspaceGeometry.iconWorkspaceContent;

  double get managedIconPickerImageScale => 1;

  String managedIconPickerTooltip(String iconId) {
    if (selectedIconCatalog == IconCatalogKind.pictograms) {
      return managedIconLabel(iconId);
    }
    if (iconId.startsWith('spb://')) {
      return managedIconPreviewId(iconId).substring(6);
    }
    return iconId.split('/').last;
  }

  Widget managedIconPickerFrame(
    String iconId, {
    required bool selected,
    Key? key,
    double? contentSize,
  }) =>
      managedCatalogIconFrame(context, iconId,
          selected: selected,
          key: key,
          contentKey: ValueKey('managedIconContent-$iconId'),
          skinFrames: true,
          contentSize: contentSize ?? managedIconPickerContentSize,
          baseColor: selectedIconCatalog == IconCatalogKind.brands ||
                  selectedIconCatalog == IconCatalogKind.thirdParty
              ? Colors.white
              : WalletSkinTokens.of(context).isRetro
                  ? Theme.of(context).colorScheme.surface
                  : retroIconFrameTheme.colorScheme.surface);

  Widget buildManagedIconPickerEntry(
    String iconId, {
    double? contentSize,
  }) {
    final radius = BorderRadius.circular(
      managedIconUsesCompactPickerFrame ? managedIconFrameRadius : 7,
    );
    return Tooltip(
      message: managedIconPickerTooltip(iconId),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onSecondaryTapDown: (details) => openSpbObjectContextMenu(
          (position) => unawaited(showManagedIconMenu(iconId, position)),
          details.globalPosition,
        ),
        onLongPressStart: (details) => openSpbObjectContextMenu(
          (position) => unawaited(showManagedIconMenu(iconId, position)),
          details.globalPosition,
        ),
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            borderRadius: radius,
            onTap: () {
              spbCentralWorkspaceFocusNode.requestFocus();
              setState(() => selectedManagedIconId = iconId);
            },
            child: managedIconPickerFrame(
              iconId,
              key: ValueKey('managedIconFrame-$iconId'),
              selected: selectedManagedIconId == iconId,
              contentSize: contentSize,
            ),
          ),
        ),
      ),
    );
  }

  Widget managedIconDragFeedback(String iconId) {
    final dimension = managedIconUsesCompactPickerFrame
        ? WorkspaceGeometry.iconWorkspaceCell
        : 82.0;
    return Material(
      color: Colors.transparent,
      child: SizedBox.square(
        dimension: dimension,
        child: managedIconPickerFrame(iconId, selected: true),
      ),
    );
  }

  Widget buildManagedIconDraggable(String iconId, Widget child) {
    final data = ManagedIconDragData(iconId);
    if (spbWideMultiSelectEnabled) {
      return PointerDraggable<ManagedIconDragData>(
        data: data,
        maxSimultaneousDrags: 1,
        feedback: managedIconDragFeedback(iconId),
        childWhenDragging: Opacity(opacity: 0.35, child: child),
        child: child,
      );
    }
    return LongPressDraggable<ManagedIconDragData>(
      data: data,
      maxSimultaneousDrags: 1,
      feedback: managedIconDragFeedback(iconId),
      childWhenDragging: Opacity(opacity: 0.35, child: child),
      child: child,
    );
  }

  bool get retroWorkspaceTapMenus =>
      skinTokens.isRetro &&
      (defaultTargetPlatform == TargetPlatform.android ||
          skinNarrowLayout(context));

  Widget spbIconCreationMenuTarget({required Widget child}) {
    return GestureDetector(
      key: const Key('spbIconWorkspaceCreationTarget'),
      behavior: HitTestBehavior.translucent,
      onTapUp: (details) => showSpbIconCreationMenu(details.globalPosition),
      onSecondaryTapDown: (details) =>
          showSpbIconCreationMenu(details.globalPosition),
      onLongPressStart: (details) =>
          showSpbIconCreationMenu(details.globalPosition),
      child: child,
    );
  }

  List<PopupMenuEntry<String>> get spbIconCreationMenuItems => const [
        PopupMenuItem(
          key: Key('createIconFolderWorkspaceAction'),
          value: 'folder',
          child: ContextMenuLabel('Создать папку',
              icon: Icons.create_new_folder_outlined),
        ),
        PopupMenuItem(
          key: Key('uploadIconWorkspaceAction'),
          value: 'upload',
          child: ContextMenuLabel('Загрузить иконку из файла',
              icon: Icons.file_upload_outlined),
        ),
        PopupMenuItem(
          key: Key('pasteIconWorkspaceAction'),
          value: 'paste',
          child: ContextMenuLabel('Вставить иконку из буфера обмена',
              icon: Icons.content_paste),
        ),
      ];

  Future<void> showSpbIconCreationMenu(Offset globalPosition) async {
    if (spbObjectMenuPointerActive) return;
    final overlay = Overlay.of(context).context.findRenderObject() as RenderBox;
    final selected = await showSkinMenu<String>(
      context: context,
      preferPopup: true,
      position: RelativeRect.fromRect(
        overlay.globalToLocal(globalPosition) & const Size(1, 1),
        Offset.zero & overlay.size,
      ),
      items: spbIconCreationMenuItems,
    );
    if (!mounted) return;
    await runSpbIconCreationAction(selected);
  }

  Future<void> runSpbIconCreationAction(String? selected) async {
    if (selected == 'folder') {
      await editIconFolder();
    } else if (selected == 'upload') {
      await uploadManagedIcon();
    } else if (selected == 'paste') {
      await pasteManagedIcon();
    }
  }

  Widget buildSpbIconWorkspace({
    bool showHeader = true,
    bool showPersistentScrollbar = false,
  }) {
    final narrowFiveColumnGrid = skinNarrowLayout(context);
    final SliverGridDelegate pickerGridDelegate = narrowFiveColumnGrid
        ? const SliverGridDelegateWithFixedCrossAxisCount(crossAxisCount: 5)
        : const WorkspaceGridDelegate.iconWorkspace();
    final query = searchController.text.trim().toLowerCase();
    final visible = managedIconIdsFor(selectedIconCatalog)
        .where(
          (iconId) =>
              query.isEmpty ||
              managedIconLabel(iconId).toLowerCase().contains(query),
        )
        .toList()
      ..sort(
        (a, b) => managedIconLabel(a)
            .toLowerCase()
            .compareTo(managedIconLabel(b).toLowerCase()),
      );
    final error = iconLibraryLoadError;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (showHeader) spbSectionHeader(selectedIconCatalog.label),
        Expanded(
          child: spbIconCreationMenuTarget(
            child: iconLibraryLoading
                ? const Center(child: CircularProgressIndicator())
                : error != null
                    ? Center(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(Icons.error_outline, size: 42),
                            const SizedBox(height: 8),
                            const Text('Не удалось загрузить каталог иконок.'),
                            TextButton(
                              onPressed: ensureManagedIconLibraryLoaded,
                              child: const Text('Повторить'),
                            ),
                          ],
                        ),
                      )
                    : ExternalImageDropTarget(
                        key: const Key('managedIconDropTarget'),
                        onImage: (bytes, fileName) => addManagedIcon(
                          bytes,
                          fileName,
                          selectedIconCatalog,
                        ),
                        child: visible.isEmpty
                            ? const Center(
                                child: Text(
                                  'В этой папке пока нет иконок.\n'
                                  'Загрузите файл или перетащите его сюда.',
                                  textAlign: TextAlign.center,
                                ),
                              )
                            : Scrollbar(
                                key: const Key('spbIconGridScrollbar'),
                                controller: spbIconGridScrollController,
                                thumbVisibility: showPersistentScrollbar,
                                trackVisibility: showPersistentScrollbar,
                                interactive: true,
                                child: GridView.builder(
                                  controller: spbIconGridScrollController,
                                  padding: const EdgeInsets.only(
                                      right: WorkspaceGeometry.treeScrollbar),
                                  gridDelegate: pickerGridDelegate,
                                  itemCount: visible.length,
                                  itemBuilder: (context, index) {
                                    final iconId = visible[index];
                                    return KeyedSubtree(
                                      key: ValueKey('managedIcon-$iconId'),
                                      child: buildManagedIconDraggable(
                                        iconId,
                                        LayoutBuilder(
                                          builder: (context, constraints) {
                                            final contentSize =
                                                narrowFiveColumnGrid
                                                    ? min(
                                                        managedIconPickerContentSize,
                                                        constraints.maxWidth *
                                                            managedIconPickerContentSize /
                                                            WorkspaceGeometry
                                                                .iconWorkspaceCell,
                                                      )
                                                    : null;
                                            return buildManagedIconPickerEntry(
                                              iconId,
                                              contentSize: contentSize,
                                            );
                                          },
                                        ),
                                      ),
                                    );
                                  },
                                ),
                              ),
                      ),
          ),
        ),
      ],
    );
  }

  Widget buildSpbTemplateTree({
    bool compactRows = false,
    double? fixedFolderRowWidth,
    ScrollController? scrollController,
  }) {
    final iconSize = spbTemplateTreeIconSize;
    final rowHeight = max(spbEntryRowHeight * 1.2, iconSize);
    final labelStyle = spbTemplateTreeLabelStyle;
    final labelStrut = spbTemplateTreeLabelStrut;
    final folderStyle = spbTemplateFolderLabelStyle;
    final folderStrut = spbTemplateFolderLabelStrut;
    final query = searchController.text.trim().toLowerCase();

    final tree = ListView(
      controller: scrollController,
      padding:
          const EdgeInsets.only(top: WorkspaceGeometry.treeTop, bottom: 12),
      children: [
        for (final folder in spbTemplateFolderNames)
          if (query.isEmpty ||
              spbTemplatesInFolder(folder, query).isNotEmpty ||
              spbTemplateFolderMatchesQuery(folder, query)) ...[
            DragTarget<CardTemplate>(
              key: ValueKey('spbTemplateFolderDrop-$folder'),
              onWillAcceptWithDetails: (details) =>
                  spbTemplateFolderFor(details.data) != folder,
              onAcceptWithDetails: (details) =>
                  unawaited(moveSpbTemplatesToFolder(details.data, folder)),
              builder: (context, candidates, rejected) => pinSpbTreeRow(
                  fixedFolderRowWidth,
                  Material(
                    color: candidates.isEmpty
                        ? Colors.transparent
                        : skinTokens.isRetro
                            ? const Color(0xffcce9cf)
                            : skinTokens.primary.withValues(alpha: 0.10),
                    child: GestureDetector(
                      key: ValueKey('spbTemplateFolder-$folder'),
                      onSecondaryTapDown: (details) =>
                          showSpbTemplateFolderMenu(
                              folder, details.globalPosition),
                      onLongPressStart: (details) => showSpbTemplateFolderMenu(
                          folder, details.globalPosition),
                      child: ListTile(
                        dense: true,
                        minTileHeight: rowHeight,
                        minLeadingWidth: iconSize,
                        horizontalTitleGap: 5,
                        minVerticalPadding: 0,
                        contentPadding:
                            const EdgeInsets.only(left: 6, right: 8),
                        selected: selectedTemplateFolder == folder,
                        selectedTileColor: skinTokens.isRetro
                            ? const Color(0xffcfe9fb)
                            : skinTokens.selection,
                        selectedColor:
                            skinTokens.isRetro ? null : skinTokens.onSelection,
                        leading: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            spbExpansionMark(
                              query.isNotEmpty ||
                                  expandedTemplateFolders.contains(folder),
                            ),
                            const SizedBox(width: 6),
                            spbSizedDataIcon(
                              templateFolderSettings
                                      .where((entry) =>
                                          entry.name == folder && !entry.hidden)
                                      .firstOrNull
                                      ?.iconId ??
                                  defaultIconForCategoryPath(folder),
                              iconSize,
                              fallbackColor: categoryPictogramColor(
                                  templateFolderSettings
                                      .where((entry) =>
                                          entry.name == folder && !entry.hidden)
                                      .firstOrNull
                                      ?.colorId),
                            ),
                          ],
                        ),
                        title: Text(
                          folder,
                          style: folderStyle,
                          strutStyle: folderStrut,
                          maxLines: 1,
                          softWrap: false,
                          overflow: fixedFolderRowWidth == null
                              ? TextOverflow.visible
                              : TextOverflow.ellipsis,
                        ),
                        trailing: Text(
                          '${spbTemplatesInFolder(folder, query).length}',
                          style: workspaceCountStyle,
                        ),
                        onTap: () => openSpbTemplateFolder(folder),
                      ),
                    ),
                  )),
            ),
            if (query.isNotEmpty || expandedTemplateFolders.contains(folder))
              for (final template in spbTemplatesInFolder(folder, query))
                buildSpbTemplateDraggable(
                  template,
                  GestureDetector(
                    key: ValueKey('spbTemplate-${template.id}'),
                    onDoubleTap: () {
                      selectedTemplateFolder = folder;
                      openTemplatePreview(template);
                    },
                    onSecondaryTapDown: (details) => showSpbTemplateTreeMenu(
                        template, folder, details.globalPosition),
                    onLongPressStart: (details) => showSpbTemplateTreeMenu(
                        template, folder, details.globalPosition),
                    child: ListTile(
                      dense: true,
                      minTileHeight: rowHeight,
                      minLeadingWidth: iconSize,
                      horizontalTitleGap: 5,
                      minVerticalPadding: 0,
                      contentPadding: const EdgeInsets.only(left: 46),
                      visualDensity: VisualDensity.standard,
                      selected: selectedTemplateIds.contains(template.id) ||
                          selectedTemplateId == template.id,
                      selectedTileColor: skinTokens.isRetro
                          ? const Color(0xffcfe9fb)
                          : skinTokens.selection,
                      selectedColor:
                          skinTokens.isRetro ? null : skinTokens.onSelection,
                      leading: spbSizedDataIcon(
                        template.iconId,
                        iconSize,
                        fallbackColor: templateDisplayPictogramColor(template),
                      ),
                      title: Text(
                        templateLabelInFolder(template.name, folder),
                        style: labelStyle,
                        strutStyle: labelStrut,
                        maxLines: 1,
                        softWrap: false,
                        overflow: TextOverflow.visible,
                      ),
                      onTap: () {
                        selectedTemplateFolder = folder;
                        selectSpbTemplateFromPrimaryClick(template);
                      },
                    ),
                  ),
                ),
          ],
      ],
    );
    return buildSpbTreeViewport((_) => tree);
  }

  String spbTemplateFolderFor(CardTemplate template) =>
      templateFolderFor(template.name, template.categoryPath);

  List<String> get spbTemplateFolderNames => {
        ...defaultTemplateFolders.where((name) => !templateFolderSettings
            .any((entry) => entry.name == name && entry.hidden)),
        ...templateFolderSettings
            .where((entry) => !entry.hidden)
            .map((entry) => entry.name),
        for (final template in templates) spbTemplateFolderFor(template),
      }.toList()
        ..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));

  bool spbTemplateFolderMatchesQuery(String folder, String query) =>
      spbExactSearch
          ? spbExactSearchMatches([folder], query)
          : folder.toLowerCase().contains(query.toLowerCase());

  bool spbTemplateMatchesQuery(CardTemplate template, String query) {
    if (query.isEmpty) return true;
    final folder = spbTemplateFolderFor(template);
    final values = [
      template.name,
      templateLabelInFolder(template.name, folder)
    ];
    return spbTemplateFolderMatchesQuery(folder, query) ||
        (spbExactSearch
            ? spbExactSearchMatches(values, query)
            : values.any(
                (value) => value.toLowerCase().contains(query.toLowerCase())));
  }

  List<CardTemplate> spbTemplatesInFolder(String folder, String query) =>
      templates
          .where((template) =>
              spbTemplateFolderFor(template) == folder &&
              spbTemplateMatchesQuery(template, query))
          .toList()
        ..sort((a, b) {
          final byName = templateLabelInFolder(a.name, folder)
              .toLowerCase()
              .compareTo(templateLabelInFolder(b.name, folder).toLowerCase());
          return byName == 0 ? a.id.compareTo(b.id) : byName;
        });

  void openSpbTemplateFolder(String folder) {
    setState(() {
      selectedTemplateFolder = folder;
      if (!expandedTemplateFolders.add(folder)) {
        expandedTemplateFolders.remove(folder);
      }
      selectedTemplateIds.clear();
      selectedTemplateId = spbTemplatesInFolder(folder, '').firstOrNull?.id;
    });
  }

  Future<void> showSpbTemplateFolderMenu(String folder, Offset position) async {
    setState(() {
      selectedTemplateFolder = folder;
      selectedTemplateIds.clear();
      selectedTemplateId = spbTemplatesInFolder(folder, '').firstOrNull?.id;
    });
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted) return;
    await showSpbTemplateImportMenu(position, folder: folder);
  }

  Future<void> editSpbTemplateFolder(String? folder) async {
    final wallet = spbWallet;
    if (wallet == null) {
      showTemplateActionMessage(
          'Откройте или создайте базу перед изменением папок.');
      return;
    }
    if (!ensureSpbWalletWritable()) return;
    final appearance = templateFolderSettings
        .where((entry) => entry.name == folder && !entry.hidden)
        .firstOrNull;
    await showVaultEditor<_CategoryEditorDraft, _CategoryEditorDialogState>(
      builder: (_, key) => CategoryEditorDialog(
        key: key,
        editing: folder != null,
        allowDelete: false,
        initialName: folder ?? '',
        initialIconId:
            appearance?.iconId ?? defaultIconForCategoryPath(folder ?? ''),
        initialColorId: appearance?.colorId ?? 'template_white',
      ),
      draft: (editor) => editor.buildDraft(),
      persist: (saved) => saveTemplateFolder(wallet, folder, saved),
    );
  }

  Future<bool> saveTemplateFolder(
    SpbWalletDatabase wallet,
    String? folder,
    _CategoryEditorDraft saved,
  ) async {
    if (!ensureSpbWalletWritable()) return false;
    SessionUndoEntry? undoEntry;
    try {
      undoEntry = await captureSessionUndo(
          folder == null
              ? 'Создание категории шаблонов: ${saved.name}'
              : 'Изменение папки шаблонов: $folder',
          saved.iconId);
      if (folder == null) {
        wallet.createTemplateFolder(saved.name,
            iconId: saved.iconId, colorId: saved.colorId);
      } else {
        wallet.editTemplateFolder(folder, saved.name,
            iconId: saved.iconId, colorId: saved.colorId);
      }
      markVaultDirty();
      final written = await writeBackSpbWallet();
      setState(() {
        applySpbSnapshot(wallet.loadSnapshot());
        selectedTemplateFolder = canonicalTemplateFolder(saved.name);
        expandedTemplateFolders.remove(folder);
        expandedTemplateFolders.add(selectedTemplateFolder!);
        if (written) message = null;
      });
      commitSessionUndo(undoEntry);
      return true;
    } catch (error) {
      discardSessionUndo(undoEntry);
      showTemplateActionMessage('Не удалось сохранить папку шаблонов: $error');
      return false;
    }
  }

  Future<void> showSpbTemplateTreeMenu(
    CardTemplate template,
    String folder,
    Offset position,
  ) async {
    setState(() {
      selectedTemplateFolder = folder;
      if (!selectedTemplateIds.contains(template.id)) {
        selectedTemplateIds
          ..clear()
          ..add(template.id);
        selectedTemplateId = template.id;
      }
    });
    // Finish changing the visible folder before attaching the menu overlay.
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted) return;
    await showSpbTemplateMenu(template, position);
  }

  Future<void> showSpbTemplateMenu(
    CardTemplate template,
    Offset globalPosition,
  ) async {
    if (!selectedTemplateIds.contains(template.id)) {
      setState(() {
        selectedTemplateIds
          ..clear()
          ..add(template.id);
        selectedTemplateId = template.id;
      });
    }
    final actionTemplates = selectedSpbTemplatesForAction(template);
    final multiple = actionTemplates.length > 1;
    final overlay = Overlay.of(context).context.findRenderObject() as RenderBox;
    final selected = await showSkinMenu<String>(
      context: context,
      sheetHeader: (_) => buildModernTemplateMenuHeader(template),
      position: RelativeRect.fromRect(
        overlay.globalToLocal(globalPosition) & const Size(1, 1),
        Offset.zero & overlay.size,
      ),
      items: [
        if (!multiple)
          const PopupMenuItem(
            key: Key('createTemplateFromIconContextAction'),
            value: 'create',
            child: ContextMenuLabel('Создать шаблон',
                icon: Icons.note_add_outlined),
          ),
        if (!multiple)
          const PopupMenuItem(
            key: Key('viewTemplateContextAction'),
            value: 'view',
            child:
                ContextMenuLabel('Просмотр', icon: Icons.visibility_outlined),
          ),
        if (!multiple)
          const PopupMenuItem(
            key: Key('editTemplateContextAction'),
            value: 'edit',
            child: ContextMenuLabel('Редактировать', icon: Icons.edit_outlined),
          ),
        if (!multiple)
          const PopupMenuItem(
            key: Key('copyTemplateContextAction'),
            value: 'copy',
            child: ContextMenuLabel('Копировать', icon: Icons.content_copy),
          ),
        if (!multiple)
          const PopupMenuItem(
            key: Key('exportTemplateContextAction'),
            value: 'export',
            child: ContextMenuLabel('Экспортировать',
                icon: Icons.file_upload_outlined),
          ),
        if (!multiple)
          const PopupMenuItem(
            key: Key('importTemplateFromIconContextAction'),
            value: 'import',
            child: ContextMenuLabel('Импортировать шаблон',
                icon: Icons.file_open_outlined),
          ),
        PopupMenuItem(
          key: const Key('deleteTemplateContextAction'),
          value: 'delete',
          child: ContextMenuLabel(
            multiple
                ? 'Удалить шаблоны (${actionTemplates.length})'
                : 'Удалить',
            icon: Icons.delete_outline,
          ),
        ),
      ],
    );
    if (!mounted || selected == null) return;
    if (selected == 'create') {
      await openTemplateDialog();
    } else if (selected == 'view') {
      await openTemplatePreview(template);
    } else if (selected == 'edit') {
      await openTemplateDialog(template: template);
    } else if (selected == 'copy') {
      await cloneSpbTemplate(template);
    } else if (selected == 'export') {
      await exportSelectedSpbTemplate();
    } else if (selected == 'import') {
      await importSpbTemplate();
    } else if (selected == 'delete') {
      if (multiple) {
        await deleteSpbTemplatesWithConfirmation(actionTemplates);
      } else {
        await deleteTemplateWithConfirmation(template);
      }
    }
  }

  Future<void> deleteSpbTemplatesWithConfirmation(
    List<CardTemplate> selectedTemplates,
  ) async {
    if (!ensureSpbWalletWritable() || selectedTemplates.isEmpty) return;
    final selectedIds = selectedTemplates.map((entry) => entry.id).toSet();
    final linkedCount =
        items.where((item) => selectedIds.contains(item.templateId)).length;
    if (linkedCount > 0) {
      showTemplateActionMessage(
        'Нельзя массово удалить выбранные шаблоны: '
        'с ними связано карточек: $linkedCount. Удалите их по одному, '
        'чтобы выбрать замену.',
      );
      return;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        shape: skinAlertShape(context, 0),
        title: const Text('Удалить шаблоны'),
        content: Text(
          'Выбранные шаблоны (${selectedTemplates.length}) будут перемещены '
          'во внутреннюю корзину.',
        ),
        actions: [
          TextButton(
            key: const Key('confirmDeleteSelectedTemplatesButton'),
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('Удалить'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Отмена'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    final wallet = spbWallet;
    if (wallet == null) return;
    SessionUndoEntry? undoEntry;
    try {
      undoEntry = await captureSessionUndo(
        'Удаление шаблонов: ${selectedTemplates.length}',
        selectedTemplates.first.iconId,
      );
      for (final template in selectedTemplates) {
        sessionTrashTemplateIds.add(template.id);
        sessionTrash.add(
          SessionTrashEntry(
            kind: SessionTrashKind.template,
            id: template.id,
            title: template.displayName,
            iconId: template.iconId,
          ),
        );
      }
      setState(() {
        templates = templates
            .where((entry) => !selectedIds.contains(entry.id))
            .toList();
        templatesById.removeWhere((id, _) => selectedIds.contains(id));
        selectedTemplateIds.clear();
        selectedTemplateId = templates.firstOrNull?.id;
      });
      commitSessionUndo(undoEntry);
    } catch (error) {
      discardSessionUndo(undoEntry);
      showTemplateActionMessage('Не удалось удалить шаблоны: $error');
    }
  }

  /// Wide layouts drag templates with the mouse (or a pen) onto a template
  /// folder of the left panel; a finger keeps scrolling.
  Widget buildSpbTemplateDraggable(CardTemplate template, Widget child) {
    if (!spbWideMultiSelectEnabled || spbWallet == null) return child;
    return PointerDraggable<CardTemplate>(
      data: template,
      maxSimultaneousDrags: spbWalletWritable ? 1 : 0,
      dragAnchorStrategy: pointerDragAnchorStrategy,
      feedback: Material(
        key: ValueKey('spbTemplateDragFeedback-${template.id}'),
        color: Colors.transparent,
        child: Container(
          width: 104,
          padding: const EdgeInsets.all(8),
          decoration: BoxDecoration(
            color: const Color(0xffedf7fe),
            border: Border.all(color: const Color(0xff367ca8)),
            boxShadow: const [
              BoxShadow(color: Colors.black26, blurRadius: 6),
            ],
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              spbSizedDataIcon(
                template.iconId,
                42,
                fallbackColor: templateDisplayPictogramColor(template),
              ),
              const SizedBox(height: 4),
              Text(
                template.displayName,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style: const TextStyle(color: Color(0xff16212a)),
              ),
            ],
          ),
        ),
      ),
      childWhenDragging: Opacity(opacity: 0.35, child: child),
      child: child,
    );
  }

  /// Moves the dragged template, or every selected template when the dragged
  /// one is part of a multiple selection, to [folder]. A "Папка: название"
  /// name follows the folder.
  Future<void> moveSpbTemplatesToFolder(
    CardTemplate dragged,
    String folder,
  ) async {
    final wallet = spbWallet;
    if (wallet == null || !ensureSpbWalletWritable()) return;
    final moving = selectedTemplateIds.length > 1 &&
            selectedTemplateIds.contains(dragged.id)
        ? templates
            .where((entry) => selectedTemplateIds.contains(entry.id))
            .toList()
        : [dragged];
    final changed = [
      for (final template in moving)
        if (spbTemplateFolderFor(template) != folder) template,
    ];
    if (changed.isEmpty) return;
    SessionUndoEntry? undoEntry;
    try {
      undoEntry = await captureSessionUndo(
        changed.length == 1
            ? 'Перемещение шаблона: ${changed.single.displayName}'
            : 'Перемещение шаблонов: ${changed.length}',
        changed.first.iconId,
      );
      for (final template in changed) {
        final moved = CardTemplate(
          id: template.id,
          name: templateNameInFolder(template.name, folder),
          iconId: template.iconId,
          colorId: template.colorId,
          fields: template.fields,
          builtIn: template.builtIn,
          embeddedIconBase64: template.embeddedIconBase64,
          iconFileName: template.iconFileName,
          spbColor: template.spbColor,
          categoryPath: folder,
        );
        wallet.saveTemplate(spbTemplateDraftFor(prepareSpbTemplate(
          moved,
          false,
        )));
      }
      markVaultDirty();
      final written = await writeBackSpbWallet();
      final updated = wallet.loadSnapshot();
      if (!mounted) return;
      setState(() {
        applySpbSnapshot(updated);
        selectedTemplateFolder = folder;
        expandedTemplateFolders.add(folder);
        selectedTemplateId = changed.first.id;
        if (written) message = null;
      });
      commitSessionUndo(undoEntry);
      showTemplateActionMessage(changed.length == 1
          ? 'Шаблон «${changed.single.displayName}» перемещён в «$folder».'
          : 'Шаблонов перемещено в «$folder»: ${changed.length}.');
    } catch (error) {
      discardSessionUndo(undoEntry);
      showTemplateActionMessage('Не удалось переместить шаблон: $error');
    }
  }

  Future<void> cloneSpbTemplate(CardTemplate template) async {
    final folder = spbTemplateFolderFor(template);
    final existingNames = templates
        .where((entry) => spbTemplateFolderFor(entry) == folder)
        .map((entry) => entry.displayName)
        .toSet();
    var suffix = 1;
    var cloneName = '${template.displayName} ($suffix)';
    while (existingNames.contains(cloneName)) {
      suffix++;
      cloneName = '${template.displayName} ($suffix)';
    }
    final clone = CardTemplate(
      id: makeId('tpl'),
      name: cloneName,
      iconId: template.iconId,
      colorId: template.colorId,
      spbColor: template.spbColor,
      categoryPath: template.displayCategoryPath,
      fields: [
        for (final field in template.fields)
          FieldDefinition(
            id: field.id,
            label: field.label,
            type: field.type,
            required: field.required,
            secret: field.secret,
          ),
      ],
    );
    final saved = await saveSpbTemplateDefinition(clone, isNew: true);
    if (saved) {
      showTemplateActionMessage('Создана копия шаблона «$cloneName».');
    }
  }

  Widget buildSpbTemplateWorkspace({
    bool showHeader = true,
    bool showPersistentScrollbar = false,
  }) {
    final gridIconSize = spbTemplateGridIconSize;
    final gridCellSize = spbTemplateGridCellSize;
    final gridLabelHeight = spbTemplateGridLabelHeight;
    final gridLabelFontScale = spbAppleTemplateBottomFontScale;
    final query = searchController.text.trim().toLowerCase();
    final visible = templates
        .where(
          (template) =>
              (selectedTemplateFolder == null ||
                  spbTemplateFolderFor(template) == selectedTemplateFolder) &&
              spbTemplateMatchesQuery(template, query),
        )
        .toList()
      ..sort(
        (a, b) =>
            a.displayName.toLowerCase().compareTo(b.displayName.toLowerCase()),
      );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (showHeader)
          spbSectionHeader(
            selectedTemplateFolder == null
                ? 'Шаблоны'
                : 'Шаблоны / $selectedTemplateFolder',
            fontSize: spbEntryHeadingFontSize,
            trailing: spbResourceIcon(
                'icon_templates.png', WorkspaceGeometry.smallIcon),
          ),
        Expanded(
          child: GestureDetector(
            key: const Key('spbTemplateWorkspace'),
            behavior: HitTestBehavior.translucent,
            onTapUp: retroWorkspaceTapMenus
                ? (details) => showSpbTemplateImportMenu(details.globalPosition)
                : null,
            onSecondaryTapDown: (details) =>
                showSpbTemplateImportMenu(details.globalPosition),
            onLongPressStart: (details) =>
                showSpbTemplateImportMenu(details.globalPosition),
            child: spbTemplateGridScrollbar(
              enabled: showPersistentScrollbar,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  GridView.builder(
                    controller: spbTemplateGridScrollController,
                    padding: const EdgeInsets.only(
                        right: WorkspaceGeometry.treeScrollbar),
                    gridDelegate: spbTemplateGridDelegate,
                    itemCount: visible.length,
                    itemBuilder: (context, index) {
                      final template = visible[index];
                      return KeyedSubtree(
                        key: ValueKey('spbCentralTemplate-${template.id}'),
                        child: buildSpbTemplateDraggable(
                          template,
                          LayoutBuilder(
                            builder: (context, constraints) =>
                                buildSpbGridEntry(
                              label: template.displayName,
                              labelWidth: spbAppleWorkspaceSizing
                                  ? max(1, constraints.maxWidth - 8)
                                  : spbEntryGridLabelWidth(
                                      constraints.maxWidth),
                              iconSize: gridIconSize,
                              entryHeight: gridCellSize,
                              labelHeight: gridLabelHeight,
                              labelFontScale: gridLabelFontScale,
                              narrowAndroidLabel: spbNarrowAndroid,
                              wideAndroidLabel: spbWideAndroid,
                              desktopCardLabel: spbDesktopLayout,
                              icon: spbSizedDataIcon(
                                template.iconId,
                                gridIconSize,
                                fallbackColor: skinTokens.isRetro
                                    ? templateDisplayPictogramColor(template)
                                    : skinTileForTemplate(template).icon,
                              ),
                              onTap: () =>
                                  selectSpbTemplateFromPrimaryClick(template),
                              onDoubleTap: () => openTemplatePreview(template),
                              onContextMenu: (position) =>
                                  showSpbTemplateMenu(template, position),
                              selected:
                                  selectedTemplateIds.contains(template.id) ||
                                      selectedTemplateId == template.id,
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                  if (visible.isEmpty)
                    Center(
                      child: Text(query.isNotEmpty
                          ? 'Совпадений нет'
                          : selectedTemplateFolder == null
                              ? 'Шаблонов пока нет.'
                              : 'В этой папке пока нет шаблонов.'),
                    ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }

  Future<void> showSpbTemplateImportMenu(Offset globalPosition,
      {String? folder}) async {
    if (spbObjectMenuPointerActive) return;
    final overlay = Overlay.of(context).context.findRenderObject() as RenderBox;
    final selected = await showSkinMenu<String>(
      context: context,
      position: RelativeRect.fromRect(
        overlay.globalToLocal(globalPosition) & const Size(1, 1),
        Offset.zero & overlay.size,
      ),
      items: [
        if (folder != null)
          const PopupMenuItem(
            key: Key('editTemplateFolderContextAction'),
            value: 'editFolder',
            child: ContextMenuLabel('Редактировать папку',
                icon: Icons.edit_outlined),
          ),
        const PopupMenuItem(
          key: Key('createTemplateContextAction'),
          value: 'create',
          child:
              ContextMenuLabel('Создать шаблон', icon: Icons.note_add_outlined),
        ),
        const PopupMenuItem(
          key: Key('importTemplateContextAction'),
          value: 'import',
          child: ContextMenuLabel('Импортировать шаблон',
              icon: Icons.file_open_outlined),
        ),
      ],
    );
    if (!mounted) return;
    if (selected == 'editFolder' && folder != null) {
      await editSpbTemplateFolder(folder);
    } else if (selected == 'create') {
      await openTemplateDialog();
    } else if (selected == 'import') {
      await importSpbTemplate();
    }
  }

  bool templatesAreIdenticalForReplacement(
    CardTemplate source,
    CardTemplate candidate,
  ) {
    if (source.id == candidate.id ||
        normalizedSpbTemplateName(source.name) !=
            normalizedSpbTemplateName(candidate.name) ||
        source.fields.length != candidate.fields.length) {
      return false;
    }
    for (var index = 0; index < source.fields.length; index++) {
      final sourceField = source.fields[index];
      final candidateField = candidate.fields[index];
      if (sourceField.label.trim().toLowerCase() !=
              candidateField.label.trim().toLowerCase() ||
          sourceField.type != candidateField.type ||
          sourceField.required != candidateField.required ||
          sourceField.secret != candidateField.secret) {
        return false;
      }
    }
    return true;
  }

  CardTemplate? identicalTemplateReplacement(CardTemplate source) {
    for (final candidate in templates) {
      if (templatesAreIdenticalForReplacement(source, candidate)) {
        return candidate;
      }
    }
    return null;
  }

  Map<String, String> replacementTemplateFieldIds(
    CardTemplate source,
    CardTemplate destination,
  ) {
    final result = <String, String>{};
    final usedDestinationIds = <String>{};
    for (var index = 0; index < source.fields.length; index++) {
      final sourceField = source.fields[index];
      FieldDefinition? match;
      for (final candidate in destination.fields) {
        if (!usedDestinationIds.contains(candidate.id) &&
            candidate.id == sourceField.id) {
          match = candidate;
          break;
        }
      }
      for (final candidate in destination.fields) {
        if (match != null) break;
        if (!usedDestinationIds.contains(candidate.id) &&
            candidate.type == sourceField.type &&
            candidate.label.trim().toLowerCase() ==
                sourceField.label.trim().toLowerCase()) {
          match = candidate;
          break;
        }
      }
      if (match == null && index < destination.fields.length) {
        final candidate = destination.fields[index];
        if (!usedDestinationIds.contains(candidate.id)) match = candidate;
      }
      if (match != null) {
        result[sourceField.id] = match.id;
        usedDestinationIds.add(match.id);
      }
    }
    return result;
  }

  SecretItem itemWithReplacementTemplate(
    SecretItem item,
    CardTemplate source,
    CardTemplate destination,
  ) {
    final fieldIds = replacementTemplateFieldIds(source, destination);
    final values = <String, String>{};
    final customIds = item.customFields.map((field) => field.id).toSet();
    for (final entry in item.values.entries) {
      if (entry.key == spbDescriptionFieldId || customIds.contains(entry.key)) {
        values[entry.key] = entry.value;
        continue;
      }
      final destinationFieldId = fieldIds[entry.key];
      if (destinationFieldId != null) {
        values[destinationFieldId] = entry.value;
      }
    }
    return SecretItem(
      id: item.id,
      templateId: destination.id,
      customFields: item.customFields,
      title: item.title,
      category: item.category,
      colorId: item.colorId,
      values: values,
      modifiedAt: DateTime.now().toUtc(),
      attachments: item.attachments,
      hitCount: item.hitCount,
      iconId: item.iconId,
      backgroundImageBase64: item.backgroundImageBase64,
      spbColor: item.spbColor,
      fieldOrder: [
        for (final fieldId in item.fieldOrder) ...[
          if (customIds.contains(fieldId)) fieldId,
          if (fieldIds[fieldId] case final replacementId?) replacementId,
        ],
      ],
      hiddenFieldIds: {
        for (final fieldId in item.hiddenFieldIds) ...[
          if (customIds.contains(fieldId)) fieldId,
          if (fieldIds[fieldId] case final replacementId?) replacementId,
        ],
      },
    );
  }

  Future<bool> deleteTemplateWithConfirmation(CardTemplate template) async {
    if (!ensureSpbWalletWritable()) return false;
    final linkedItems = items
        .where((item) => item.templateId == template.id)
        .toList(growable: false);
    final replacementOptions = templates
        .where((entry) => entry.id != template.id)
        .toList(growable: false)
      ..sort(
        (first, second) =>
            first.name.toLowerCase().compareTo(second.name.toLowerCase()),
      );
    final automaticReplacement = identicalTemplateReplacement(template);
    if (linkedItems.isNotEmpty && replacementOptions.isEmpty) {
      showTemplateActionMessage(
        'Шаблон используется карточками. Сначала создайте или импортируйте '
        'другой шаблон для переноса карточек.',
      );
      return false;
    }
    var selectedReplacementId =
        automaticReplacement?.id ?? replacementOptions.firstOrNull?.id;
    final replacementId = await showDialog<String>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          backgroundColor: skinDialogBackground(context),
          surfaceTintColor: Colors.transparent,
          shape: skinAlertShape(context, 0),
          title: const Text('Удалить шаблон'),
          content: linkedItems.isEmpty
              ? Text(
                  'Шаблон «${template.displayName}» будет перемещён во внутреннюю корзину.',
                )
              : Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                      'К шаблону привязано карточек: ${linkedItems.length}. '
                      'Они будут перенесены на другой шаблон.',
                    ),
                    const SizedBox(height: 16),
                    if (automaticReplacement != null)
                      Text(
                        'Найден идентичный шаблон: '
                        '«${automaticReplacement.displayName}».',
                        key: const Key('automaticTemplateReplacementText'),
                      )
                    else
                      DropdownButtonFormField<String>(
                        key: const Key('replacementTemplateDropdown'),
                        isExpanded: true,
                        initialValue: selectedReplacementId,
                        decoration: const InputDecoration(
                          labelText: 'Шаблон для карточек',
                          border: OutlineInputBorder(),
                        ),
                        items: [
                          for (final option in replacementOptions)
                            DropdownMenuItem(
                              value: option.id,
                              child: ContextMenuLabel(
                                option.displayName,
                                icon: Icons.description_outlined,
                                maxLines: 1,
                              ),
                            ),
                        ],
                        onChanged: (value) => setDialogState(
                          () => selectedReplacementId = value,
                        ),
                      ),
                  ],
                ),
          actionsPadding: const EdgeInsets.fromLTRB(24, 8, 24, 20),
          actions: [
            SpbGradientActionButton(
              key: const Key('confirmDeleteTemplateButton'),
              icon: Icons.check,
              tooltip: 'Удалить шаблон',
              colors: const [Color(0xff43a047), Color(0xff1b5e20)],
              onTap: () => Navigator.pop(
                dialogContext,
                linkedItems.isEmpty ? '' : selectedReplacementId,
              ),
            ),
            const SizedBox(width: 8),
            SpbGradientActionButton(
              key: const Key('cancelDeleteTemplateButton'),
              icon: Icons.close,
              tooltip: 'Отмена',
              colors: const [Color(0xffd32b31), Color(0xff7f0609)],
              onTap: () => Navigator.pop(dialogContext),
            ),
          ],
        ),
      ),
    );
    if (replacementId == null || !mounted) return false;
    final replacement = linkedItems.isEmpty
        ? null
        : replacementOptions.firstWhere(
            (entry) => entry.id == replacementId,
          );
    final wallet = spbWallet;
    if (wallet == null) {
      showTemplateActionMessage(
        'Откройте или создайте базу перед удалением шаблонов.',
      );
      return false;
    }
    SessionUndoEntry? undoEntry;
    try {
      undoEntry = await captureSessionUndo(
        'Удаление шаблона: ${template.displayName}',
        template.iconId,
      );
      final reassignedItems = replacement == null
          ? const <SecretItem>[]
          : [
              for (final item in linkedItems)
                itemWithReplacementTemplate(item, template, replacement),
            ];
      for (final item in reassignedItems) {
        wallet.saveCard(
          SpbWalletCardDraft(
            id: item.id,
            title: item.title,
            description: item.values[spbDescriptionFieldId] ?? '',
            categoryPath: item.category,
            templateId: item.templateId,
            fieldValues: {
              for (final entry in item.values.entries)
                if (entry.key != spbDescriptionFieldId) entry.key: entry.value,
            },
            cardColor: item.spbColor ?? paletteColorToSpb(item.colorId),
            iconId: spbIconIdForUi(
              itemIconId(item, replacement!),
              replacement.iconId,
            ),
            backgroundImageBase64: item.backgroundImageBase64,
            fieldOrder: item.fieldOrder,
            hiddenFieldIds: item.hiddenFieldIds,
            customFields:
                item.customFields.map((field) => field.toJson()).toList(),
            modifiedAt: item.modifiedAt,
          ),
        );
      }
      if (reassignedItems.isNotEmpty) markVaultDirty();
      sessionTrashTemplateIds.add(template.id);
      sessionTrash.add(
        SessionTrashEntry(
          kind: SessionTrashKind.template,
          id: template.id,
          title: template.displayName,
          iconId: template.iconId,
        ),
      );
      setState(() {
        templates = templates
            .where((entry) => entry.id != template.id)
            .toList(growable: false);
        templatesById.remove(template.id);
        final reassignedById = {
          for (final item in reassignedItems) item.id: item,
        };
        items = [
          for (final item in items) reassignedById[item.id] ?? item,
        ];
        itemsById.addAll(reassignedById);
        if (selectedTemplateId == template.id) {
          selectedTemplateId = replacement?.id ??
              (templates.isEmpty ? null : templates.first.id);
        }
        message = reassignedItems.isEmpty
            ? null
            : 'Карточки (${reassignedItems.length}) перенесены в шаблон '
                '«${replacement!.name}».';
      });
      commitSessionUndo(undoEntry);
      return true;
    } catch (error) {
      discardSessionUndo(undoEntry);
      sessionTrashTemplateIds.remove(template.id);
      sessionTrash.removeWhere(
        (entry) =>
            entry.kind == SessionTrashKind.template && entry.id == template.id,
      );
      showTemplateActionMessage('Не удалось удалить шаблон: $error');
      return false;
    }
  }

  CategoryTreeNode categoryNodeAt(CategoryTreeNode root, String path) {
    var current = root;
    for (final part in categoryParts(path)) {
      final next = current.children[part];
      if (next == null) return root;
      current = next;
    }
    return current;
  }

  Widget buildSpbFolderGrid({
    bool showPersistentScrollbar = false,
    bool allowItemDragging = true,
  }) {
    final narrowAndroid = spbNarrowAndroid;
    final wideAndroid = spbWideAndroid;
    final desktopLayout = defaultTargetPlatform == TargetPlatform.windows ||
        defaultTargetPlatform == TargetPlatform.linux;
    final gridIconSize = spbEntryGridIconSize;
    final gridEntryHeight = spbEntryGridHeight;
    final gridLabelHeight = spbEntryGridLabelHeight;
    final searchQuery = spbSubmittedSearchQuery;
    final showingSearchResults = searchQuery.isNotEmpty;
    final root = buildCategoryTree(
      showingSearchResults ? items : filteredItems(),
    );
    final node = categoryNodeAt(root, selectedCategoryPath);
    final folders = showingSearchResults
        ? [
            for (final path in spbMatchingFolderPaths(searchQuery))
              if (categoryNodeAt(root, path).path == path)
                categoryNodeAt(root, path),
          ]
        : (node.children.values.toList()
          ..sort(
            (a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()),
          ));
    final cards = showingSearchResults
        ? spbMatchingCards(searchQuery)
        : ([...node.cards]..sort(
            (a, b) => a.title.toLowerCase().compareTo(b.title.toLowerCase()),
          ));
    final t = skinTokens;
    final modern = !t.isRetro;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (modern)
          buildModernWorkspaceHeader(
            objectCount: folders.length + cards.length,
            title: showingSearchResults ? 'Результаты поиска' : null,
          )
        else
          showingSearchResults
              ? spbSectionHeader(
                  'Результаты поиска',
                  fontSize: narrowAndroid
                      ? WorkspaceGeometry.headingFontSize +
                          WorkspaceGeometry.narrowCenterFontIncrease
                      : wideAndroid
                          ? WorkspaceGeometry.headingFontSize +
                              WorkspaceGeometry.wideAndroidCenterFontIncrease
                          : WorkspaceGeometry.headingFontSize,
                  trailing: const Icon(Icons.search,
                      size: WorkspaceGeometry.smallIcon),
                )
              : selectedCategoryPath.isEmpty
                  ? spbSectionHeader(
                      'Мои записи',
                      fontSize: narrowAndroid
                          ? WorkspaceGeometry.headingFontSize +
                              WorkspaceGeometry.narrowCenterFontIncrease
                          : wideAndroid
                              ? WorkspaceGeometry.headingFontSize +
                                  WorkspaceGeometry
                                      .wideAndroidCenterFontIncrease
                              : WorkspaceGeometry.headingFontSize,
                      trailing: spbCurrentFolderHeaderIcon(),
                    )
                  : Container(
                      height: WorkspaceGeometry.headerHeight,
                      padding: const EdgeInsets.only(left: 12, right: 6),
                      decoration: const BoxDecoration(
                        gradient: LinearGradient(
                          colors: [Color(0xffb9dcf5), Color(0xfff2f9fe)],
                        ),
                        border: Border(bottom: BorderSide(color: _spbBorder)),
                      ),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(
                              categoryParts(selectedCategoryPath).last,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color: const Color(0xff18364d),
                                fontSize: narrowAndroid
                                    ? WorkspaceGeometry.headingFontSize +
                                        WorkspaceGeometry
                                            .narrowCenterFontIncrease
                                    : wideAndroid
                                        ? WorkspaceGeometry.headingFontSize +
                                            WorkspaceGeometry
                                                .wideAndroidCenterFontIncrease
                                        : WorkspaceGeometry.headingFontSize,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                          spbCurrentFolderHeaderIcon(),
                        ],
                      ),
                    ),
        Expanded(
          child: ColoredBox(
            color: selectedCategoryPath.isEmpty ||
                    categoryColorsByPath[selectedCategoryPath] == null
                ? (modern ? t.work : Colors.transparent)
                : modern
                    ? Color.lerp(
                        t.work,
                        skinTileForFolder(
                          categoryColorsByPath[selectedCategoryPath],
                        ).tile,
                        0.5,
                      )!
                    : colorById(categoryColorsByPath[selectedCategoryPath]!).bg,
            child: buildSpbCardMarqueeWorkspace(
              cards: cards,
              child: GestureDetector(
                key: const Key('spbCentralWorkspace'),
                behavior: HitTestBehavior.translucent,
                onTapUp: retroWorkspaceTapMenus
                    ? (details) => showSpbCreationMenu(details.globalPosition)
                    : null,
                onSecondaryTapDown: (details) =>
                    showSpbCreationMenu(details.globalPosition),
                onLongPressStart: (details) =>
                    showSpbCreationMenu(details.globalPosition),
                child: spbFolderGridScrollbar(
                  enabled: showPersistentScrollbar,
                  child: GridView.builder(
                    controller: spbFolderGridScrollController,
                    padding: const EdgeInsets.only(
                        right: WorkspaceGeometry.treeScrollbar),
                    gridDelegate: spbEntryGridDelegate,
                    itemCount: folders.length + cards.length,
                    itemBuilder: (context, index) {
                      if (index < folders.length) {
                        final folder = folders[index];
                        final folderEntry = LayoutBuilder(
                          builder: (context, constraints) => buildSpbGridEntry(
                            cardModeFrame: true,
                            label: folder.name,
                            labelWidth:
                                spbEntryGridLabelWidth(constraints.maxWidth),
                            iconSize: gridIconSize,
                            entryHeight: gridEntryHeight,
                            labelHeight: gridLabelHeight,
                            icon: spbSizedDataIcon(
                              folder.iconId ??
                                  defaultIconForCategoryPath(folder.path),
                              gridIconSize,
                              fallbackColor: modern
                                  ? skinTileForFolder(folder.colorId).icon
                                  : categoryPictogramColor(folder.colorId),
                            ),
                            onTap: () => openSpbFolder(folder.path),
                            onContextMenu: (position) =>
                                showSpbFolderMenu(folder, position),
                            boldLabel: true,
                            narrowAndroidLabel: narrowAndroid,
                            wideAndroidLabel: wideAndroid,
                          ),
                        );
                        return KeyedSubtree(
                          key: ValueKey('spbCentralFolder-${folder.path}'),
                          child: Container(
                            key: spbGridEntryKey('folder:${folder.path}'),
                            child: buildSpbCategoryDropTarget(
                              categoryPath: folder.path,
                              child: buildSpbFolderDraggable(
                                folder: folder,
                                enabled: allowItemDragging,
                                child: folderEntry,
                              ),
                            ),
                          ),
                        );
                      }
                      final item = cards[index - folders.length];
                      final template = templateFor(item.templateId);
                      final cardEntry = LayoutBuilder(
                        builder: (context, constraints) => buildSpbGridEntry(
                          cardModeFrame: true,
                          label: item.title,
                          labelKey: ValueKey('spbCardGridLabel-${item.id}'),
                          labelWidth:
                              spbEntryGridLabelWidth(constraints.maxWidth),
                          iconSize: gridIconSize,
                          entryHeight: gridEntryHeight,
                          labelHeight: gridLabelHeight,
                          selected: selectedItemIds.contains(item.id) ||
                              selectedItemId == item.id,
                          icon: spbCardIconWithAttachmentMark(
                            item: item,
                            template: template,
                            dimension: gridIconSize,
                            attachmentMarkKey:
                                ValueKey('cardAttachmentArrow-${item.id}'),
                          ),
                          onTap: () => selectSpbCardFromPrimaryClick(item),
                          onContextMenu: (position) =>
                              showSpbCardMenu(item, position),
                          narrowAndroidLabel: narrowAndroid,
                          wideAndroidLabel: wideAndroid,
                          desktopCardLabel: desktopLayout,
                        ),
                      );
                      return KeyedSubtree(
                        key: ValueKey('spbCentralCard-${item.id}'),
                        child: Container(
                          key: spbGridEntryKey('card:${item.id}'),
                          child: allowItemDragging
                              ? PointerDraggable<SecretItem>(
                                  data: item,
                                  maxSimultaneousDrags:
                                      spbWallet == null ? 0 : 1,
                                  dragAnchorStrategy: pointerDragAnchorStrategy,
                                  feedback: Material(
                                    color: Colors.transparent,
                                    child: Container(
                                      width: 104,
                                      padding: const EdgeInsets.all(8),
                                      decoration: BoxDecoration(
                                        color: const Color(0xffedf7fe),
                                        border: Border.all(
                                          color: const Color(0xff367ca8),
                                        ),
                                        boxShadow: const [
                                          BoxShadow(
                                            color: Colors.black26,
                                            blurRadius: 6,
                                          ),
                                        ],
                                      ),
                                      child: Column(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          spbSizedDataIcon(
                                            itemIconId(item, template),
                                            42,
                                            fallbackColor: itemPictogramColor(
                                                item, template),
                                          ),
                                          const SizedBox(height: 4),
                                          Text(
                                            item.title,
                                            maxLines: 2,
                                            overflow: TextOverflow.ellipsis,
                                            textAlign: TextAlign.center,
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                  childWhenDragging: Opacity(
                                    opacity: 0.35,
                                    child: cardEntry,
                                  ),
                                  child: cardEntry,
                                )
                              : cardEntry,
                        ),
                      );
                    },
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  Future<void> showSpbCreationMenu(
    Offset globalPosition, {
    String? destinationCategoryPath,
    bool preferPopup = false,
  }) async {
    if (spbObjectMenuPointerActive) return;
    final targetCategoryPath = destinationCategoryPath ?? selectedCategoryPath;
    final overlay = Overlay.of(context).context.findRenderObject() as RenderBox;
    final selected = await showSkinMenu<String>(
      context: context,
      preferPopup: preferPopup,
      position: RelativeRect.fromRect(
        overlay.globalToLocal(globalPosition) & const Size(1, 1),
        Offset.zero & overlay.size,
      ),
      items: [
        const PopupMenuItem(
          key: Key('createFolderRootContextAction'),
          value: 'folder',
          child: ContextMenuLabel('Создать папку',
              icon: Icons.create_new_folder_outlined),
        ),
        const PopupMenuItem(
          key: Key('createCardRootContextAction'),
          value: 'card',
          child: ContextMenuLabel('Создать карточку',
              icon: Icons.note_add_outlined),
        ),
        const PopupMenuItem(
          key: Key('importRootContextAction'),
          value: 'import',
          child: ContextMenuLabel('Импорт', icon: Icons.file_open_outlined),
        ),
      ],
    );
    if (!mounted) return;
    if (selected == 'card') {
      await openItemDialog(initialCategory: targetCategoryPath);
    } else if (selected == 'folder') {
      await openCategoryEditorDialog(
        folder: null,
        parentPath: targetCategoryPath,
      );
    } else if (selected == 'import') {
      await importSpbWalletCards(destinationCategoryPath: targetCategoryPath);
    }
  }

  Future<void> showSpbFolderMenu(
    CategoryTreeNode folder,
    Offset globalPosition,
  ) async {
    if (spbContextMenuOpen) return;
    spbContextMenuOpen = true;
    final overlay = Overlay.of(context).context.findRenderObject() as RenderBox;
    String? selected;
    try {
      selected = await showSkinMenu<String>(
        context: context,
        sheetHeader: (_) => buildModernFolderMenuHeader(folder),
        position: RelativeRect.fromRect(
          overlay.globalToLocal(globalPosition) & const Size(1, 1),
          Offset.zero & overlay.size,
        ),
        items: const [
          PopupMenuItem(
            key: Key('viewFolderContextAction'),
            value: 'view',
            child:
                ContextMenuLabel('Просмотр', icon: Icons.visibility_outlined),
          ),
          PopupMenuItem(
            key: Key('createInFolderContextAction'),
            value: 'create',
            child: ContextMenuLabel('Создать',
                icon: Icons.add, trailing: Icons.chevron_right),
          ),
          PopupMenuItem(
            key: Key('editFolderContextAction'),
            value: 'edit',
            child: ContextMenuLabel('Редактировать', icon: Icons.edit_outlined),
          ),
          PopupMenuItem(
            key: Key('moveFolderContextAction'),
            value: 'move',
            child: ContextMenuLabel('Переместить',
                icon: Icons.drive_file_move_outline),
          ),
          PopupMenuItem(
            key: Key('exportFolderContextAction'),
            value: 'export',
            child: ContextMenuLabel('Экспортировать',
                icon: Icons.file_upload_outlined),
          ),
          PopupMenuItem(
            key: Key('importFolderContextAction'),
            value: 'import',
            child: ContextMenuLabel('Импортировать',
                icon: Icons.file_open_outlined),
          ),
          PopupMenuItem(
            key: Key('deleteFolderContextAction'),
            value: 'delete',
            child: ContextMenuLabel('Удалить', icon: Icons.delete_outline),
          ),
        ],
      );
    } finally {
      spbContextMenuOpen = false;
    }
    if (!mounted || selected == null) return;
    switch (selected) {
      case 'view':
        openSpbFolder(folder.path);
        break;
      case 'create':
        await Future<void>.delayed(Duration.zero);
        if (!mounted) return;
        final creationAction = await showSpbFolderCreationMenu(
          globalPosition,
        );
        if (!mounted) return;
        if (creationAction == 'folder') {
          await openCategoryEditorDialog(
            folder: null,
            parentPath: folder.path,
          );
        } else if (creationAction == 'card') {
          await openItemDialog(initialCategory: folder.path);
        }
        break;
      case 'edit':
        await openCategoryEditorDialog(folder: folder);
        break;
      case 'move':
        await moveSpbFolder(folder);
        break;
      case 'export':
        await exportSpbItems(
          items
              .where(
                (item) =>
                    item.category == folder.path ||
                    item.category.startsWith('${folder.path} / '),
              )
              .toList(),
          suggestedName: folder.name,
          categoryPath: folder.path,
        );
        break;
      case 'import':
        await importSpbWalletCards(destinationCategoryPath: folder.path);
        break;
      case 'delete':
        await deleteCategoryWithConfirmation(folder);
        break;
    }
  }

  Future<String?> showSpbFolderCreationMenu(Offset globalPosition) async {
    final overlay = Overlay.of(context).context.findRenderObject() as RenderBox;
    final submenuPosition = Offset(
      min(globalPosition.dx + 180, overlay.size.width - 1),
      min(globalPosition.dy + 48, overlay.size.height - 1),
    );
    return showSkinMenu<String>(
      context: context,
      position: RelativeRect.fromRect(
        overlay.globalToLocal(submenuPosition) & const Size(1, 1),
        Offset.zero & overlay.size,
      ),
      items: [
        const PopupMenuItem(
          key: Key('createFolderInFolderContextAction'),
          value: 'folder',
          child: ContextMenuLabel('Создать папку',
              icon: Icons.create_new_folder_outlined),
        ),
        const PopupMenuItem(
          key: Key('createCardInFolderContextAction'),
          value: 'card',
          child: ContextMenuLabel('Создать карточку',
              icon: Icons.note_add_outlined),
        ),
      ],
    );
  }

  Future<void> showSpbCardMenu(SecretItem item, Offset globalPosition) async {
    if (spbContextMenuOpen) return;
    if (!selectedItemIds.contains(item.id)) {
      setState(() {
        selectedItemIds
          ..clear()
          ..add(item.id);
        selectedItemId = item.id;
      });
    }
    final actionItems = selectedSpbCardsForAction(item);
    final multiple = actionItems.length > 1;
    spbContextMenuOpen = true;
    final overlay = Overlay.of(context).context.findRenderObject() as RenderBox;
    String? selected;
    try {
      selected = await showSkinMenu<String>(
        context: context,
        sheetHeader: (_) => buildModernCardMenuHeader(item),
        position: RelativeRect.fromRect(
          overlay.globalToLocal(globalPosition) & const Size(1, 1),
          Offset.zero & overlay.size,
        ),
        items: [
          if (!multiple)
            const PopupMenuItem(
              key: Key('viewCardContextAction'),
              value: 'view',
              child:
                  ContextMenuLabel('Просмотр', icon: Icons.visibility_outlined),
            ),
          if (!multiple)
            const PopupMenuItem(
              key: Key('createCardContextAction'),
              value: 'create',
              child: ContextMenuLabel('Создать', icon: Icons.add),
            ),
          if (!multiple)
            const PopupMenuItem(
              key: Key('editCardContextAction'),
              value: 'edit',
              child:
                  ContextMenuLabel('Редактировать', icon: Icons.edit_outlined),
            ),
          if (!multiple)
            const PopupMenuItem(
              key: Key('copyCardContextAction'),
              value: 'copy',
              child: ContextMenuLabel('Копировать', icon: Icons.content_copy),
            ),
          PopupMenuItem(
            key: const Key('moveCardContextAction'),
            value: 'move',
            child: ContextMenuLabel(
              multiple
                  ? 'Переместить карточки (${actionItems.length})'
                  : 'Переместить',
              icon: Icons.drive_file_move_outline,
            ),
          ),
          PopupMenuItem(
            key: const Key('exportObjectContextAction'),
            value: 'export',
            child: ContextMenuLabel(
              multiple
                  ? 'Экспортировать карточки (${actionItems.length})'
                  : 'Экспортировать',
              icon: Icons.file_upload_outlined,
            ),
          ),
          if (!multiple)
            const PopupMenuItem(
              key: Key('importCardContextAction'),
              value: 'import',
              child: ContextMenuLabel('Импортировать',
                  icon: Icons.file_open_outlined),
            ),
          PopupMenuItem(
            key: const Key('deleteCardContextAction'),
            value: 'delete',
            child: ContextMenuLabel(
              multiple ? 'Удалить карточки (${actionItems.length})' : 'Удалить',
              icon: Icons.delete_outline,
            ),
          ),
        ],
      );
    } finally {
      spbContextMenuOpen = false;
    }
    if (!mounted || selected == null) return;
    switch (selected) {
      case 'view':
        await openCardPreviewDialog(item);
        break;
      case 'create':
        await openItemDialog(initialCategory: item.category);
        break;
      case 'edit':
        await openItemDialog(item: item);
        break;
      case 'export':
        await exportSpbItems(
          actionItems,
          suggestedName: actionItems.length == 1
              ? item.title
              : defaultMultiCardExportName(),
        );
        break;
      case 'copy':
        await cloneSpbCard(item);
        break;
      case 'move':
        if (multiple) {
          await moveSpbCards(actionItems);
        } else {
          await moveSpbCard(item);
        }
        break;
      case 'import':
        await importSpbWalletCards(destinationCategoryPath: item.category);
        break;
      case 'delete':
        if (multiple) {
          await deleteSpbCardsWithConfirmation(actionItems);
        } else {
          await deleteItemWithConfirmation(item);
        }
        break;
    }
  }

  Future<String?> showMoveTargetDialog({
    required String initialPath,
    Set<String> excludedPaths = const {},
  }) {
    var selectedPath = excludedPaths.contains(initialPath) ? '' : initialPath;
    final targets = <String>[
      '',
      ...categoryPaths.where((path) => !excludedPaths.contains(path)),
    ]..sort((a, b) {
        if (a.isEmpty) return -1;
        if (b.isEmpty) return 1;
        return a.toLowerCase().compareTo(b.toLowerCase());
      });
    return showDialog<String>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) {
          final media = MediaQuery.sizeOf(context);
          final compact = Platform.isAndroid ||
              Theme.of(context).platform == TargetPlatform.android ||
              media.width < 700;
          return Dialog(
            insetPadding: compact ? EdgeInsets.zero : const EdgeInsets.all(24),
            shape: skinDialogShape(context),
            clipBehavior: WalletSkinTokens.of(context).isRetro
                ? Clip.none
                : Clip.antiAlias,
            child: SizedBox(
              key: const Key('moveTargetSurface'),
              width: compact ? media.width : min(media.width - 48, 440),
              height: compact ? media.height : min(media.height - 48, 620),
              child: SafeArea(
                child: Column(
                  children: [
                    Container(
                      height: 48,
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      alignment: Alignment.centerLeft,
                      decoration: skinDialogHeaderDecoration(context),
                      child: const Text(
                        'Выберите папку',
                        style: TextStyle(fontSize: 19),
                      ),
                    ),
                    Expanded(
                      child: ListView.builder(
                        key: const Key('moveTargetFolderList'),
                        itemCount: targets.length,
                        itemBuilder: (context, index) {
                          final path = targets[index];
                          final depth = categoryParts(path).length;
                          final selected = selectedPath == path;
                          return Padding(
                            padding: EdgeInsets.only(left: depth * 14.0),
                            child: ListTile(
                              key: ValueKey('moveTarget-$path'),
                              selected: selected,
                              selectedTileColor: skinSelectionColor(context),
                              selectedColor: skinOnSelectionColor(context),
                              leading: path.isEmpty
                                  ? const Icon(Icons.account_balance_wallet)
                                  : categoryFolderIcon(
                                      categoryIconsByPath[path] ??
                                          defaultIconForCategoryPath(path),
                                      categoryColorsByPath[path],
                                    ),
                              title: Text(
                                path.isEmpty
                                    ? 'Мои записи'
                                    : categoryParts(path).last,
                              ),
                              onTap: () =>
                                  setDialogState(() => selectedPath = path),
                            ),
                          );
                        },
                      ),
                    ),
                    Container(
                      height: 64,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 8,
                      ),
                      decoration: skinDialogFooterDecoration(context),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.start,
                        children: [
                          SpbGradientActionButton(
                            key: const Key('cancelMoveButton'),
                            icon: Icons.close,
                            tooltip: 'Отменить перемещение',
                            colors: const [
                              Color(0xffff5a5f),
                              Color(0xffa90000),
                            ],
                            onTap: () => Navigator.pop(dialogContext),
                          ),
                          const SizedBox(width: 6),
                          SpbGradientActionButton(
                            key: const Key('confirmMoveButton'),
                            icon: Icons.check,
                            tooltip: 'Подтвердить перемещение',
                            colors: const [
                              Color(0xff5bc96d),
                              Color(0xff08772f),
                            ],
                            onTap: () =>
                                Navigator.pop(dialogContext, selectedPath),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  Future<void> moveSpbCard(SecretItem item) async {
    final wallet = spbWallet;
    if (wallet == null || !ensureSpbWalletWritable()) return;
    final target = await showMoveTargetDialog(initialPath: item.category);
    if (target == null || target == item.category || !mounted) return;
    await moveSpbCardTo(item, target);
  }

  Future<void> moveSpbCards(List<SecretItem> selectedCards) async {
    final wallet = spbWallet;
    if (wallet == null || !ensureSpbWalletWritable() || selectedCards.isEmpty) {
      return;
    }
    final initialPath =
        selectedCards.map((item) => item.category).toSet().length == 1
            ? selectedCards.first.category
            : selectedCategoryPath;
    final target = await showMoveTargetDialog(initialPath: initialPath);
    if (target == null || !mounted) return;
    final moving = selectedCards
        .where((item) => item.category != target)
        .toList(growable: false);
    if (moving.isEmpty) return;
    SessionUndoEntry? undoEntry;
    try {
      undoEntry = await captureSessionUndo(
        'Перемещение карточек: ${moving.length}',
        itemIconId(moving.first, templateFor(moving.first.templateId)),
      );
      for (final item in moving) {
        wallet.moveCard(item.id, target);
      }
      markVaultDirty();
      final written = await writeBackSpbWallet();
      final snapshot = wallet.loadSnapshot();
      setState(() {
        applySpbSnapshot(snapshot);
        selectedCategoryPath = target;
        selectedItemIds
          ..clear()
          ..addAll(moving.map((item) => item.id));
        selectedItemId = moving.first.id;
        if (written) message = null;
      });
      commitSessionUndo(undoEntry);
    } catch (error) {
      discardSessionUndo(undoEntry);
      showSpbOperationMessage('Не удалось переместить карточки: $error');
    }
  }

  Future<void> moveSpbCardTo(SecretItem item, String target) async {
    final wallet = spbWallet;
    if (wallet == null || !ensureSpbWalletWritable()) return;
    if (target == item.category || !mounted) return;
    SessionUndoEntry? undoEntry;
    try {
      undoEntry = await captureSessionUndo(
        'Перемещение карточки: ${item.title}',
        itemIconId(item, templateFor(item.templateId)),
      );
      wallet.moveCard(item.id, target);
      markVaultDirty();
      final written = await writeBackSpbWallet();
      setState(() {
        final moved = SecretItem(
          id: item.id,
          templateId: item.templateId,
          title: item.title,
          category: target,
          colorId: item.colorId,
          values: item.values,
          modifiedAt: DateTime.now().toUtc(),
          attachments: item.attachments,
          hitCount: item.hitCount,
          iconId: item.iconId,
          backgroundImageBase64: item.backgroundImageBase64,
          spbColor: item.spbColor,
          fieldOrder: item.fieldOrder,
          hiddenFieldIds: item.hiddenFieldIds,
          customFields: item.customFields,
        );
        items = [
          for (final entry in items)
            if (entry.id == item.id) moved else entry,
        ];
        itemsById[item.id] = moved;
        selectedCategoryPath = target;
        selectedItemId = item.id;
        if (written) message = null;
      });
      commitSessionUndo(undoEntry);
    } catch (error) {
      discardSessionUndo(undoEntry);
      setState(() => message = 'Не удалось переместить карточку: $error');
    }
  }

  String spbFolderParentPath(CategoryTreeNode folder) {
    final parentParts = categoryParts(folder.path);
    if (parentParts.isNotEmpty) parentParts.removeLast();
    return parentParts.join(' / ');
  }

  String spbMovedFolderPath(CategoryTreeNode folder, String targetParentPath) {
    return [
      if (targetParentPath.isNotEmpty) targetParentPath,
      folder.name,
    ].join(' / ');
  }

  bool canMoveSpbFolderTo(
    CategoryTreeNode folder,
    String targetParentPath,
  ) {
    if (targetParentPath == spbFolderParentPath(folder) ||
        targetParentPath == folder.path ||
        targetParentPath.startsWith('${folder.path} / ')) {
      return false;
    }
    final movedPath = spbMovedFolderPath(folder, targetParentPath);
    return !categoryPaths.contains(movedPath);
  }

  Widget buildSpbCategoryDropTarget({
    required String categoryPath,
    required Widget child,
  }) {
    return DragTarget<Object>(
      onWillAcceptWithDetails: (details) {
        if (spbWallet == null || !spbWalletWritable) return false;
        final data = details.data;
        if (data is SecretItem) return data.category != categoryPath;
        if (data is CategoryTreeNode) {
          return canMoveSpbFolderTo(data, categoryPath);
        }
        return false;
      },
      onAcceptWithDetails: (details) {
        final data = details.data;
        if (data is SecretItem) {
          unawaited(moveSpbCardTo(data, categoryPath));
        } else if (data is CategoryTreeNode) {
          unawaited(moveSpbFolderTo(data, categoryPath));
        }
      },
      builder: (context, candidates, rejected) {
        final t = WalletSkinTokens.of(context);
        if (!t.isRetro) {
          return AnimatedContainer(
            duration: const Duration(milliseconds: 120),
            decoration: candidates.isEmpty
                ? null
                : BoxDecoration(
                    color: t.primary.withValues(alpha: 0.10),
                    borderRadius: BorderRadius.circular(12),
                  ),
            foregroundDecoration: candidates.isEmpty
                ? null
                : BoxDecoration(
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: t.primary, width: 1.5),
                  ),
            child: child,
          );
        }
        return AnimatedContainer(
          duration: const Duration(milliseconds: 120),
          decoration: candidates.isEmpty
              ? null
              : const BoxDecoration(color: Color(0xffd7f4df)),
          foregroundDecoration: candidates.isEmpty
              ? null
              : BoxDecoration(
                  border: Border.all(color: const Color(0xff16833c), width: 2),
                ),
          child: child,
        );
      },
    );
  }

  Widget buildSpbFolderDraggable({
    required CategoryTreeNode folder,
    required bool enabled,
    required Widget child,
  }) {
    if (!enabled) return child;
    return PointerDraggable<CategoryTreeNode>(
      data: folder,
      maxSimultaneousDrags: spbWallet == null || !spbWalletWritable ? 0 : 1,
      dragAnchorStrategy: pointerDragAnchorStrategy,
      feedback: Material(
        key: ValueKey('spbFolderDragFeedback-${folder.path}'),
        color: Colors.transparent,
        child: Container(
          width: 104,
          padding: const EdgeInsets.all(8),
          decoration: BoxDecoration(
            color: const Color(0xffedf7fe),
            border: Border.all(color: const Color(0xff16833c)),
            boxShadow: const [
              BoxShadow(color: Colors.black26, blurRadius: 6),
            ],
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              spbSizedDataIcon(
                folder.iconId ?? defaultIconForCategoryPath(folder.path),
                42,
                fallbackColor: categoryPictogramColor(folder.colorId),
              ),
              const SizedBox(height: 4),
              Text(
                folder.name,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
              ),
            ],
          ),
        ),
      ),
      childWhenDragging: Opacity(opacity: 0.35, child: child),
      child: child,
    );
  }

  Future<void> moveSpbFolder(CategoryTreeNode folder) async {
    final wallet = spbWallet;
    if (wallet == null || !ensureSpbWalletWritable()) return;
    final currentParent = spbFolderParentPath(folder);
    final excluded = categoryPaths
        .where(
          (path) => path == folder.path || path.startsWith('${folder.path} / '),
        )
        .toSet();
    final target = await showMoveTargetDialog(
      initialPath: currentParent,
      excludedPaths: excluded,
    );
    if (target == null || target == currentParent || !mounted) return;
    await moveSpbFolderTo(folder, target);
  }

  Future<void> moveSpbFolderTo(
    CategoryTreeNode folder,
    String targetParentPath,
  ) async {
    final wallet = spbWallet;
    if (wallet == null || !ensureSpbWalletWritable() || !mounted) return;
    if (!canMoveSpbFolderTo(folder, targetParentPath)) return;
    SessionUndoEntry? undoEntry;
    try {
      undoEntry = await captureSessionUndo(
        'Перемещение папки: ${folder.name}',
        folder.iconId ?? defaultIconForCategoryPath(folder.path),
      );
      wallet.moveCategory(folder.path, targetParentPath);
      markVaultDirty();
      final written = await writeBackSpbWallet();
      final snapshot = wallet.loadSnapshot();
      final newPath = spbMovedFolderPath(folder, targetParentPath);
      final movedExpandedPaths = <String>{
        for (final path in expandedCategoryPaths)
          if (path == folder.path || path.startsWith('${folder.path} / '))
            '$newPath${path.substring(folder.path.length)}',
      };
      final targetParts = categoryParts(targetParentPath);
      final targetAncestorPaths = <String>{
        for (var index = 1; index <= targetParts.length; index++)
          targetParts.take(index).join(' / '),
      };
      if (!mounted) {
        discardSessionUndo(undoEntry);
        return;
      }
      setState(() {
        applySpbSnapshot(snapshot);
        expandedCategoryPaths.removeWhere(
          (path) => path == folder.path || path.startsWith('${folder.path} / '),
        );
        expandedCategoryPaths
          ..addAll(targetAncestorPaths)
          ..addAll(movedExpandedPaths);
        selectedCategoryPath = newPath;
        selectedCategoryId = categoryIdsByPath[newPath];
        if (written) message = null;
      });
      commitSessionUndo(undoEntry);
    } catch (error) {
      discardSessionUndo(undoEntry);
      if (mounted) {
        setState(
          () => message = 'Не удалось переместить папку: $error',
        );
      }
    }
  }

  Widget buildSpbGridEntry({
    required String label,
    required Widget icon,
    required VoidCallback onTap,
    VoidCallback? onDoubleTap,
    required ValueChanged<Offset> onContextMenu,
    Key? labelKey,
    bool selected = false,
    double labelWidth = WorkspaceGeometry.labelWidth,
    double iconSize = WorkspaceGeometry.largeIcon,
    double entryHeight = WorkspaceGeometry.gridCell,
    double labelHeight = WorkspaceGeometry.labelHeight,
    bool boldLabel = false,
    bool showLabel = true,
    bool narrowAndroidLabel = false,
    bool wideAndroidLabel = false,
    bool desktopCardLabel = false,
    bool cardModeFrame = false,
    double labelFontScale = 1,
  }) {
    final t = skinTokens;
    final modern = !t.isRetro;
    // Light and Dark card mode: the selection frame is grey, half as round
    // and 25 % thinner (owner decision, 30.10.2026).
    final frameColor = cardModeFrame
        ? (skinIsDark(context)
            ? invertedColor(managedIconFrameGrey)
            : managedIconFrameGrey)
        : t.primary;
    final frameRadius = cardModeFrame ? 6.0 : 12.0;
    final frameWidth = cardModeFrame ? 1.5 : 2.0;
    final stabilizeAndroidLabel =
        defaultTargetPlatform == TargetPlatform.android;
    const selectedDecoration = BoxDecoration(
      gradient: LinearGradient(
        colors: [Color(0xffb9dcf5), Color(0xffedf7fe)],
      ),
    );
    final baseLabelStrut = narrowAndroidLabel
        ? WorkspaceGeometry.narrowCenterItemNameStrut
        : wideAndroidLabel
            ? WorkspaceGeometry.wideAndroidCenterItemNameStrut
            : desktopCardLabel
                ? WorkspaceGeometry.desktopCardNameStrut
                : WorkspaceGeometry.itemNameStrut;
    final baseLabelStyle = narrowAndroidLabel
        ? (boldLabel
            ? WorkspaceGeometry.narrowCenterFolderStyle
            : WorkspaceGeometry.narrowCenterItemNameStyle)
        : wideAndroidLabel
            ? (boldLabel
                ? WorkspaceGeometry.wideAndroidCenterFolderStyle
                : WorkspaceGeometry.wideAndroidCenterItemNameStyle)
            : (boldLabel
                    ? WorkspaceGeometry.folderStyle
                    : desktopCardLabel
                        ? WorkspaceGeometry.desktopCardNameStyle
                        : WorkspaceGeometry.itemNameStyle)
                .copyWith(
                color: modern ? (selected ? t.onSelection : t.onSurface) : null,
                fontWeight: modern && selected ? FontWeight.w600 : null,
              );
    final labelStrut = scaleSpbStrutStyle(baseLabelStrut, labelFontScale);
    final labelStyle = scaleSpbTextStyle(baseLabelStyle, labelFontScale);
    Widget interactiveRegion(Widget child) => GestureDetector(
          behavior: HitTestBehavior.opaque,
          onSecondaryTapDown: (details) => openSpbObjectContextMenu(
            onContextMenu,
            details.globalPosition,
          ),
          onLongPressStart: (details) => openSpbObjectContextMenu(
            onContextMenu,
            details.globalPosition,
          ),
          child: InkWell(
            onTap: onTap,
            onDoubleTap: onDoubleTap,
            child: child,
          ),
        );
    return SizedBox(
      width: max(WorkspaceGeometry.gridCell, labelWidth),
      height: entryHeight,
      child: Column(
        children: [
          SizedBox(
            height: narrowAndroidLabel
                ? WorkspaceGeometry.iconTop *
                    WorkspaceGeometry.narrowAndroidScale
                : wideAndroidLabel
                    ? WorkspaceGeometry.iconTop *
                        WorkspaceGeometry.wideAndroidGridScale
                    : WorkspaceGeometry.iconTop,
          ),
          interactiveRegion(
            SizedBox(
              width: iconSize,
              height: iconSize +
                  WorkspaceGeometry.labelGap *
                      (narrowAndroidLabel
                          ? WorkspaceGeometry.narrowAndroidScale
                          : wideAndroidLabel
                              ? WorkspaceGeometry.wideAndroidGridScale
                              : 1),
              child: Align(
                alignment: Alignment.topCenter,
                child: SizedBox.square(
                  dimension: iconSize,
                  // Light and Dark draw the icon on the window background
                  // without a tile; selection is only a frame.
                  child: modern
                      ? Container(
                          foregroundDecoration: selected
                              ? BoxDecoration(
                                  borderRadius:
                                      BorderRadius.circular(frameRadius),
                                  border: Border.all(
                                      color: frameColor, width: frameWidth),
                                )
                              : null,
                          padding: EdgeInsets.all(iconSize * 0.04),
                          child: FittedBox(fit: BoxFit.contain, child: icon),
                        )
                      : Container(
                          decoration: selected ? selectedDecoration : null,
                          child: FittedBox(fit: BoxFit.contain, child: icon),
                        ),
                ),
              ),
            ),
          ),
          if (showLabel) ...[
            interactiveRegion(
              SizedBox(
                width: labelWidth,
                height: labelHeight,
                child: Align(
                  alignment: Alignment.topCenter,
                  child: Container(
                    decoration: !selected
                        ? null
                        : modern
                            ? BoxDecoration(
                                color: t.selection,
                                borderRadius: BorderRadius.circular(6),
                              )
                            : selectedDecoration,
                    padding: modern && selected
                        ? const EdgeInsets.symmetric(horizontal: 4)
                        : null,
                    child: Text(
                      label,
                      key: labelKey,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.center,
                      textScaler:
                          stabilizeAndroidLabel ? TextScaler.noScaling : null,
                      strutStyle: labelStrut,
                      style: labelStyle,
                    ),
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  void openSpbObjectContextMenu(
    ValueChanged<Offset> onContextMenu,
    Offset globalPosition,
  ) {
    spbObjectMenuPointerActive = true;
    scheduleMicrotask(() => spbObjectMenuPointerActive = false);
    onContextMenu(globalPosition);
  }

  Future<String?> askSpbExportPassword() async {
    var password = '';
    final result = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        shape: skinAlertShape(context, 4),
        title: const Text('Экспорт в базу'),
        content: TextFormField(
          autofocus: true,
          obscureText: true,
          enableSuggestions: false,
          autocorrect: false,
          decoration: const InputDecoration(
            labelText: 'Пароль (необязательно)',
            helperText: 'Оставьте поле пустым для экспорта без пароля',
            border: OutlineInputBorder(),
          ),
          onChanged: (value) => password = value,
          onFieldSubmitted: (value) => Navigator.pop(dialogContext, value),
        ),
        actionsPadding: const EdgeInsets.fromLTRB(24, 8, 24, 20),
        actions: [
          SpbGradientActionButton(
            key: const Key('confirmExportSwlButton'),
            icon: Icons.check,
            tooltip: 'Экспортировать',
            colors: const [Color(0xff43a047), Color(0xff1b5e20)],
            onTap: () => Navigator.pop(dialogContext, password),
          ),
          const SizedBox(width: 8),
          SpbGradientActionButton(
            key: const Key('cancelExportSwlButton'),
            icon: Icons.close,
            tooltip: 'Отмена',
            colors: const [Color(0xffd32b31), Color(0xff7f0609)],
            onTap: () => Navigator.pop(dialogContext),
          ),
        ],
      ),
    );
    return result;
  }

  Future<String?> askSpbImportPassword() async {
    final controller = TextEditingController();
    final result = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Введите пароль базы'),
        content: TextField(
          controller: controller,
          autofocus: true,
          obscureText: true,
          enableSuggestions: false,
          autocorrect: false,
          decoration: const InputDecoration(
            labelText: 'Пароль',
            border: OutlineInputBorder(),
          ),
          onSubmitted: (_) => Navigator.pop(dialogContext, controller.text),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Отмена'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, controller.text),
            child: const Text('Открыть'),
          ),
        ],
      ),
    );
    controller.clear();
    controller.dispose();
    return result;
  }

  String safeSpbFileName(String value) {
    final safe = value.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_').trim();
    return '${safe.isEmpty ? 'Экспорт' : safe}.swl';
  }

  String normalizedSpbTemplateName(String value) => value.trim().toLowerCase();

  String defaultMultiCardExportName([DateTime? value]) {
    final now = value ?? DateTime.now();
    String two(int number) => number.toString().padLeft(2, '0');
    return 'import_card_${two(now.hour)}-${two(now.minute)}-${two(now.second)}_'
        '${two(now.day)}-${two(now.month)}-${now.year}';
  }

  SpbWalletTemplateRecord? existingSpbTemplateForImport(
    SpbWalletTemplateRecord source,
    List<SpbWalletTemplateRecord> destinationTemplates,
  ) {
    bool compatible(SpbWalletTemplateRecord candidate) {
      if (candidate.fields.length != source.fields.length) return false;
      final remaining = candidate.fields.toList();
      for (final field in source.fields) {
        final index = remaining.indexWhere((other) =>
            other.name.trim().toLowerCase() ==
                field.name.trim().toLowerCase() &&
            other.fieldTypeId == field.fieldTypeId);
        if (index < 0) return false;
        remaining.removeAt(index);
      }
      return true;
    }

    for (final candidate in destinationTemplates) {
      if (candidate.id == source.id && compatible(candidate)) return candidate;
    }
    final sourceName = normalizedSpbTemplateName(source.name);
    for (final candidate in destinationTemplates) {
      if (normalizedSpbTemplateName(candidate.name) == sourceName &&
          compatible(candidate)) {
        return candidate;
      }
    }
    return null;
  }

  Map<String, String> importedFieldIdsForExistingTemplate(
    SpbWalletTemplateRecord source,
    SpbWalletTemplateRecord destination,
  ) {
    final result = <String, String>{};
    final usedDestinationIds = <String>{};
    for (var index = 0; index < source.fields.length; index++) {
      final sourceField = source.fields[index];
      final normalizedName = sourceField.name.trim().toLowerCase();
      SpbWalletTemplateFieldRecord? match;
      for (final candidate in destination.fields) {
        if (!usedDestinationIds.contains(candidate.id) &&
            candidate.id == sourceField.id &&
            candidate.name.trim().toLowerCase() == normalizedName &&
            candidate.fieldTypeId == sourceField.fieldTypeId) {
          match = candidate;
          break;
        }
      }
      for (final candidate in destination.fields) {
        if (match != null) break;
        if (!usedDestinationIds.contains(candidate.id) &&
            candidate.fieldTypeId == sourceField.fieldTypeId &&
            candidate.name.trim().toLowerCase() == normalizedName) {
          match = candidate;
          break;
        }
      }
      if (match == null) {
        for (final candidate in destination.fields) {
          if (!usedDestinationIds.contains(candidate.id) &&
              candidate.name.trim().toLowerCase() == normalizedName) {
            match = candidate;
            break;
          }
        }
      }
      if (match == null && index < destination.fields.length) {
        final candidate = destination.fields[index];
        if (!usedDestinationIds.contains(candidate.id)) match = candidate;
      }
      if (match != null) {
        result[sourceField.id] = match.id;
        usedDestinationIds.add(match.id);
      }
    }
    return result;
  }

  List<SpbWalletTemplateRecord> requiredSpbTemplatesForImport(
    SpbWalletSnapshot snapshot,
  ) {
    final result = snapshot.templates.toList();
    final sourceTemplateIds = result.map((entry) => entry.id).toSet();
    final missingTemplateIds = snapshot.cards
        .map((card) => card.templateId)
        .where((id) => !sourceTemplateIds.contains(id))
        .toSet();
    for (final missingTemplateId in missingTemplateIds) {
      final recoveredFieldIds = snapshot.cards
          .where((card) => card.templateId == missingTemplateId)
          .expand((card) => card.fieldValues.keys)
          .toSet()
          .toList()
        ..sort();
      result.add(
        SpbWalletTemplateRecord(
          id: missingTemplateId,
          name: 'Восстановленный шаблон $missingTemplateId',
          iconId: SpbWalletDatabase.defaultCardIconId,
          fields: [
            for (var index = 0; index < recoveredFieldIds.length; index++)
              SpbWalletTemplateFieldRecord(
                id: recoveredFieldIds[index],
                name: 'Сохранённое поле ${index + 1}',
                templateId: missingTemplateId,
              ),
          ],
        ),
      );
    }
    return result;
  }

  String cardIconIdForImport({
    required String sourceIconId,
    required SpbWalletSnapshot sourceSnapshot,
    required SpbWalletSnapshot destinationSnapshot,
    Random? random,
  }) {
    final normalizedSourceId = sourceIconId.trim().toUpperCase();
    final destinationIconIds = <String>{
      ...destinationSnapshot.embeddedIconPngs.keys.map(
        (id) => id.toUpperCase(),
      ),
    }..removeWhere((id) => id.isEmpty);
    final sourceIconCanBeCopied = sourceSnapshot.embeddedIconPngs.keys.any(
      (id) => id.toUpperCase() == normalizedSourceId,
    );
    if (normalizedSourceId.isNotEmpty &&
        (spbOriginalIconAssets.containsKey(normalizedSourceId) ||
            destinationIconIds.contains(normalizedSourceId) ||
            sourceIconCanBeCopied)) {
      return normalizedSourceId;
    }
    final availableIconIds = <String>{
      ...spbOriginalIconAssets.keys,
      ...destinationSnapshot.embeddedIconPngs.keys,
    }.where((id) => id.isNotEmpty).toList()
      ..sort();
    if (availableIconIds.isEmpty) {
      return SpbWalletDatabase.defaultCardIconId;
    }
    final generator = random ?? Random();
    return availableIconIds[generator.nextInt(availableIconIds.length)];
  }

  Future<String> transferSpbIcon(
    SpbWalletDatabase destination,
    String uiIconId, {
    SpbWalletDatabase? source,
    Set<String> occupiedIds = const {},
    bool useDisplayedIcons = true,
  }) async {
    final sourceId = spbIconIdForUi(uiIconId, uiIconId) ??
        SpbWalletDatabase.defaultCardIconId;
    final original = source?.readEmbeddedIconBytes(sourceId);
    Uint8List? bytes = original ??
        (useDisplayedIcons
            ? spbEmbeddedIconPngs[sourceId] ??
                spbEmbeddedIconPngs[uiIconId.toUpperCase()] ??
                brandIconPngs[uiIconId] ??
                thirdPartyIconPngs[uiIconId]
            : null);
    if (bytes == null) {
      await loadSpb64PngIconAssets();
      final asset = spbPngIconAsset(uiIconId) ?? spbPngIconAsset(sourceId);
      if (asset != null) bytes = spbPackedIconBytes(asset);
    }
    if (bytes == null && !isSpbHexId(uiIconId)) {
      final glyph = templateIconGlyph(uiIconId);
      final recorder = ui.PictureRecorder();
      final canvas = Canvas(recorder);
      final painter = TextPainter(
        text: TextSpan(
            text: String.fromCharCode(glyph.codePoint),
            style: TextStyle(
                fontFamily: glyph.fontFamily,
                package: glyph.fontPackage,
                fontSize: 56,
                color: const Color(0xff33434f))),
        textDirection: TextDirection.ltr,
      )..layout();
      painter.paint(
          canvas, Offset((64 - painter.width) / 2, (64 - painter.height) / 2));
      final picture = recorder.endRecording();
      final raster = await picture.toImage(64, 64);
      final data = await raster.toByteData(format: ui.ImageByteFormat.png);
      bytes = data?.buffer.asUint8List();
      raster.dispose();
      picture.dispose();
      painter.dispose();
    }
    // A legacy file can reference an unavailable image. Keep its ID rather
    // than silently assigning a random unrelated icon.
    if (bytes == null) return sourceId;
    var targetId = sourceId;
    if (occupiedIds.contains(sourceId)) {
      final existing = destination.readEmbeddedIconBytes(sourceId);
      final incoming = original ?? LegacySwlCodec.embeddedIconIco(bytes);
      if (existing == null || !listEquals(existing, incoming)) {
        targetId = SpbWalletDatabase.makeId();
      } else {
        return sourceId;
      }
    }
    if (original != null) {
      destination.copyEmbeddedIconFrom(source!, sourceId,
          destinationIconId: targetId);
    } else {
      destination.saveIcon(targetId, bytes);
    }
    return targetId;
  }

  Future<File> createSpbItemsExportFile(
    List<SecretItem> exportItems, {
    required String password,
    String? categoryPath,
    String? targetPath,
  }) async {
    final file = targetPath == null
        ? File(
            '${(await getTemporaryDirectory()).path}${Platform.pathSeparator}'
            'wallet_aps_export_${DateTime.now().microsecondsSinceEpoch}.swl',
          )
        : File(targetPath);
    final exportWallet = SpbWalletDatabase.create(file.path, password);
    try {
      final iconIds = <String, String>{};
      Future<String> exportIcon(String iconId) async => iconIds[iconId] ??=
          await transferSpbIcon(exportWallet, iconId, source: spbWallet);
      if (categoryPath != null && categoryPath.trim().isNotEmpty) {
        exportWallet.saveExportedFolderPath(categoryPath);
        exportWallet.ensureCategoryPath(categoryPath);
      }
      final paths = <String>{
        for (final item in exportItems) item.category,
        for (final item in exportItems)
          templateFor(item.templateId).categoryPath,
        if (categoryPath != null) categoryPath,
        if (categoryPath != null)
          ...categoryPaths.where((path) => path.startsWith('$categoryPath / ')),
      };
      final ancestors = <String>{
        for (final path in paths)
          for (var count = 1; count <= categoryParts(path).length; count++)
            categoryParts(path).take(count).join(' / '),
      }.toList()
        ..sort((a, b) =>
            categoryParts(a).length.compareTo(categoryParts(b).length));
      for (final path in ancestors) {
        exportWallet.createCategory(
            path,
            await exportIcon(
                categoryIconsByPath[path] ?? defaultIconForCategoryPath(path)),
            colorId: categoryColorsByPath[path]);
      }
      final templateIds = <String, String>{};
      final fieldIds = <String, Map<String, String>>{};
      for (final item in exportItems) {
        if (templateIds.containsKey(item.templateId)) continue;
        final template = templateFor(item.templateId);
        final exportedTemplateId = SpbWalletDatabase.makeId();
        final exportedFieldIds = <String, String>{
          for (final field in template.fields)
            if (field.id != spbDescriptionFieldId)
              field.id: SpbWalletDatabase.makeId(),
        };
        templateIds[item.templateId] = exportedTemplateId;
        fieldIds[item.templateId] = exportedFieldIds;
        exportWallet.saveTemplate(
          SpbWalletTemplateDraft(
            id: exportedTemplateId,
            name: template.name,
            iconId: await exportIcon(template.iconId),
            cardColor: template.spbColor ?? paletteColorToSpb(template.colorId),
            categoryPath: template.categoryPath,
            fields: [
              for (final field in template.fields)
                if (field.id != spbDescriptionFieldId)
                  SpbWalletTemplateFieldRecord(
                    id: exportedFieldIds[field.id]!,
                    name: field.label,
                    templateId: exportedTemplateId,
                    fieldTypeId: spbFieldTypeId(field),
                  ),
            ],
          ),
        );
      }
      for (final item in exportItems) {
        final template = templateFor(item.templateId);
        final exportedFieldIds = fieldIds[item.templateId]!;
        final cardId = SpbWalletDatabase.makeId();
        exportWallet.saveCard(
          SpbWalletCardDraft(
            id: cardId,
            title: item.title,
            description: item.values[spbDescriptionFieldId] ?? '',
            categoryPath: item.category,
            templateId: templateIds[item.templateId]!,
            customFields:
                item.customFields.map((field) => field.toJson()).toList(),
            fieldValues: {
              for (final field in item.customFields)
                field.id: item.values[field.id] ?? '',
              for (final field in template.fields)
                if (field.id != spbDescriptionFieldId &&
                    (item.values[field.id]?.isNotEmpty ?? false))
                  exportedFieldIds[field.id]!: item.values[field.id]!,
            },
            iconId: await exportIcon(itemIconId(item, template)),
            cardColor: item.spbColor ?? paletteColorToSpb(item.colorId),
            backgroundImageBase64: item.backgroundImageBase64,
            fieldOrder: [
              for (final id in item.fieldOrder) exportedFieldIds[id] ?? id
            ],
            hiddenFieldIds: {
              for (final id in item.hiddenFieldIds) exportedFieldIds[id] ?? id
            },
            modifiedAt: item.modifiedAt,
          ),
        );
        for (final attachment in item.attachments) {
          if (attachment.deleted) continue;
          final bytes = attachment.pendingBytes ??
              (attachment.id.isEmpty || spbWallet == null
                  ? null
                  : spbWallet!.readAttachmentBytes(attachment.id));
          if (bytes == null) continue;
          exportWallet.saveAttachment(
            cardId: cardId,
            fileName: attachment.fileName,
            bytes: bytes,
          );
        }
      }
    } finally {
      exportWallet.close();
    }
    return file;
  }

  Future<void> exportSpbItems(
    List<SecretItem> exportItems, {
    required String suggestedName,
    String? categoryPath,
  }) async {
    final password = await askSpbExportPassword();
    if (password == null) return;
    File? temporary;
    try {
      temporary = await createSpbItemsExportFile(
        exportItems,
        password: password,
        categoryPath: categoryPath,
      );
      final data = await temporary.readAsBytes();
      final path = await FilePicker.platform.saveFile(
        dialogTitle: 'Экспорт в базу',
        fileName: safeSpbFileName(suggestedName),
        type: FileType.custom,
        allowedExtensions: const ['swl'],
        bytes: Platform.isAndroid || Platform.isIOS ? data : null,
      );
      if (path == null) return;
      if (!Platform.isAndroid && !Platform.isIOS) {
        final outputPath =
            path.toLowerCase().endsWith('.swl') ? path : '$path.swl';
        ensureTargetIsNotActiveVault(outputPath);
        await writeBytesAtomically(File(outputPath), data);
      }
    } catch (error) {
      showSpbOperationMessage('Не удалось экспортировать базу: $error');
    } finally {
      if (temporary != null && temporary.existsSync()) {
        temporary.deleteSync();
      }
    }
  }

  Future<void> cloneSpbCard(SecretItem item) async {
    final wallet = spbWallet;
    if (wallet == null || !ensureSpbWalletWritable()) return;
    final existingTitles = items.map((entry) => entry.title).toSet();
    var suffix = 1;
    var cloneTitle = '${item.title} ($suffix)';
    while (existingTitles.contains(cloneTitle)) {
      suffix++;
      cloneTitle = '${item.title} ($suffix)';
    }
    final clonedAttachments = <SecretAttachment>[];
    try {
      for (final attachment in item.attachments) {
        final bytes = wallet.readAttachmentBytes(attachment.id);
        clonedAttachments.add(
          SecretAttachment(
            id: '',
            fileName: attachment.fileName,
            size: bytes.length,
            pendingBytes: bytes,
          ),
        );
      }
      final clone = SecretItem(
        id: makeId('item'),
        templateId: item.templateId,
        title: cloneTitle,
        category: item.category,
        colorId: item.colorId,
        values: Map<String, String>.from(item.values),
        modifiedAt: DateTime.now().toUtc(),
        attachments: clonedAttachments,
        iconId: item.iconId,
        backgroundImageBase64: item.backgroundImageBase64,
        spbColor: item.spbColor,
        fieldOrder: item.fieldOrder,
        hiddenFieldIds: item.hiddenFieldIds,
        customFields: item.customFields,
      );
      final savedId = await persistItem(clone);
      if (savedId != null) {
        showSpbOperationMessage('Создана копия карточки «$cloneTitle».');
      }
    } catch (error) {
      showSpbOperationMessage('Не удалось скопировать карточку: $error');
    }
  }

  List<String> spbImportSourceCandidates(String selectedPath) {
    final candidates = <String>[selectedPath];
    if (!Platform.isWindows) return candidates;
    try {
      final subst = Process.runSync(
        'subst',
        const <String>[],
        runInShell: false,
      );
      final resolved = resolveWindowsSubstPath(
        selectedPath,
        parseWindowsSubstMappings('${subst.stdout}'),
      );
      if (resolved != null && resolved != selectedPath) {
        candidates.insert(0, resolved);
      }
    } catch (_) {}
    if (selectedPath.length >= 3 &&
        selectedPath[0].toUpperCase() == 'S' &&
        selectedPath[1] == ':') {
      final profile = Platform.environment['USERPROFILE'];
      if (profile != null && profile.isNotEmpty) {
        final relative = selectedPath.substring(3).replaceAll('/', '\\');
        final synologyPath =
            '$profile\\SynologyDrive${relative.isEmpty ? '' : '\\$relative'}';
        if (!candidates.contains(synologyPath)) {
          candidates.insert(0, synologyPath);
        }
      }
    }
    return candidates;
  }

  Future<Uint8List> readSpbImportBytes(PlatformFile selected) async {
    final pickerBytes = selected.bytes;
    if (pickerBytes != null) return pickerBytes;
    final selectedPath = selected.path;
    if (selectedPath == null || selectedPath.trim().isEmpty) {
      throw const FormatException('Не удалось прочитать базу.');
    }
    Object? lastError;
    const retryDelays = <Duration>[
      Duration.zero,
      Duration(milliseconds: 250),
      Duration(seconds: 1),
      Duration(seconds: 3),
      Duration(seconds: 6),
    ];
    for (final delay in retryDelays) {
      if (delay != Duration.zero) await Future<void>.delayed(delay);
      for (final candidate in spbImportSourceCandidates(selectedPath)) {
        try {
          final bytes = File(candidate).readAsBytesSync();
          if (selected.size <= 0 || bytes.length == selected.size) {
            return bytes;
          }
          lastError = FileSystemException(
            'Файл прочитан не полностью: ${bytes.length} из ${selected.size} байт',
            candidate,
          );
        } catch (error) {
          lastError = error;
        }
      }
    }
    throw FormatException(
      'Не удалось прочитать базу по пути «$selectedPath»'
      '${lastError == null ? '.' : ': $lastError'}',
    );
  }

  String importedFolderCategoryPath(
    String sourcePath,
    String exportedFolderPath,
    String destinationPath,
  ) {
    final sourceParts = categoryParts(sourcePath);
    final rootParts = categoryParts(exportedFolderPath);
    if (rootParts.isEmpty) return destinationPath;
    final relativeParts = sourceParts.length >= rootParts.length &&
            listEquals(sourceParts.take(rootParts.length).toList(), rootParts)
        ? sourceParts.skip(rootParts.length)
        : const <String>[];
    return <String>[
      ...categoryParts(destinationPath),
      rootParts.last,
      ...relativeParts,
    ].join(' / ');
  }

  String legacyExportedFolderPath(
    SpbWalletSnapshot snapshot,
    String fileName,
  ) {
    final baseName = fileName.toLowerCase().endsWith('.swl')
        ? fileName.substring(0, fileName.length - 4)
        : fileName;
    final sourcePaths = buildCategoryPathsById(
      snapshot.categories,
      idOf: (entry) => entry.id,
      parentIdOf: (entry) => entry.parentId,
      nameOf: (entry) => entry.name,
    );
    final candidates = sourcePaths.values.where((path) {
      final parts = categoryParts(path);
      if (parts.isEmpty ||
          parts.last.toLowerCase() != baseName.trim().toLowerCase()) {
        return false;
      }
      return snapshot.cards.every(
        (card) =>
            card.categoryPath == path ||
            card.categoryPath.startsWith('$path / '),
      );
    }).toList()
      ..sort(
          (a, b) => categoryParts(b).length.compareTo(categoryParts(a).length));
    return candidates.firstOrNull ?? '';
  }

  Future<void> importSpbWalletCards(
      {String destinationCategoryPath = ''}) async {
    final destination = spbWallet;
    if (destination == null) {
      showSpbOperationMessage('Сначала откройте базу, в которую нужен импорт.');
      return;
    }
    if (!ensureSpbWalletWritable()) return;
    File? temporary;
    SpbWalletDatabase? source;
    SessionUndoEntry? undoEntry;
    try {
      final picked = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: const ['swl'],
        // On Windows, reading bytes inside file_picker is unreliable for
        // SUBST/network/sync drives and happens before our fallback handling.
        withData: Platform.isAndroid || Platform.isIOS,
      );
      final selected = picked?.files.single;
      if (selected == null) return;
      final directory = Directory.systemTemp;
      temporary = File(
        '${directory.path}${Platform.pathSeparator}'
        'wallet_aps_import_${DateTime.now().microsecondsSinceEpoch}.swl',
      );
      temporary.writeAsBytesSync(
        await readSpbImportBytes(selected),
        flush: true,
      );
      final sourcePath = temporary.path;
      try {
        source = SpbWalletDatabase.open(sourcePath, '');
      } catch (_) {
        final password = await askSpbImportPassword();
        if (password == null) return;
        source = SpbWalletDatabase.open(sourcePath, password);
      }
      final snapshot = source.loadSnapshot();
      var exportedFolderPath = source.loadExportedFolderPath();
      if (exportedFolderPath.isEmpty) {
        exportedFolderPath = legacyExportedFolderPath(snapshot, selected.name);
      }
      final importingFolder = exportedFolderPath.isNotEmpty;
      if (snapshot.cards.isEmpty && snapshot.cardLoadFailures.isNotEmpty) {
        throw const FormatException(
          'База несовместима: ни одну карточку не удалось прочитать.',
        );
      }
      if (snapshot.cards.any((card) => card.templateId.isEmpty)) {
        throw const FormatException(
          'База несовместима: у карточки отсутствует идентификатор шаблона.',
        );
      }
      undoEntry = await captureSessionUndo(
        'Импорт карточек: ${snapshot.cards.length}',
        'folder',
      );
      if (importingFolder) {
        final importedPaths = <String>{
          for (final category in snapshot.categories)
            importedFolderCategoryPath(
              buildCategoryPathsById(
                    snapshot.categories,
                    idOf: (entry) => entry.id,
                    parentIdOf: (entry) => entry.parentId,
                    nameOf: (entry) => entry.name,
                  )[category.id] ??
                  '',
              exportedFolderPath,
              destinationCategoryPath,
            ),
        }..removeWhere((path) => path.isEmpty);
        final conflictingTrashPaths = sessionTrashFolderPaths
            .where((trashPath) => importedPaths.any(
                  (path) =>
                      path == trashPath ||
                      path.startsWith('$trashPath / ') ||
                      trashPath.startsWith('$path / '),
                ))
            .toSet();
        sessionTrashFolderPaths.removeAll(conflictingTrashPaths);
        sessionTrash.removeWhere(
          (entry) =>
              entry.kind == SessionTrashKind.folder &&
              conflictingTrashPaths.contains(entry.id),
        );
      }
      final templateIds = <String, String>{};
      final fieldIds = <String, Map<String, String>>{};
      final destinationSnapshot = destination.loadSnapshot();
      final destinationTemplates = destinationSnapshot.templates.toList();
      final existingCategoryPaths = buildCategoryPathsById(
        destinationSnapshot.categories,
        idOf: (entry) => entry.id,
        parentIdOf: (entry) => entry.parentId,
        nameOf: (entry) => entry.name,
      ).values.toSet();
      bool inExportedFolder(String path) =>
          importingFolder &&
          (path == exportedFolderPath ||
              path.startsWith('$exportedFolderPath / '));
      String templateDestinationPath(String path) => inExportedFolder(path)
          ? importedFolderCategoryPath(
              path, exportedFolderPath, destinationCategoryPath)
          : path;
      final importedTemplateCategoryPaths = <String>{};
      final sourceTemplates = requiredSpbTemplatesForImport(snapshot);
      final importedIconIds = <String, String>{};
      final occupiedIconIds = <String>{
        ...spbOriginalIconAssets.keys,
        ...destinationSnapshot.embeddedIconPngs.keys,
        ...destinationSnapshot.templates.map((entry) => entry.iconId),
        ...destinationSnapshot.cards.map((entry) => entry.iconId),
        ...destinationSnapshot.categories.map((entry) => entry.iconId),
      };
      for (final iconId in <String>{
        ...sourceTemplates.map((entry) => entry.iconId),
        ...snapshot.cards.map((entry) => entry.iconId),
        ...snapshot.categories.map((entry) => entry.iconId),
      }.where((id) => id.isNotEmpty)) {
        importedIconIds[iconId] = await transferSpbIcon(destination, iconId,
            source: source,
            occupiedIds: occupiedIconIds,
            useDisplayedIcons: false);
        occupiedIconIds.add(importedIconIds[iconId]!);
      }
      final templatesToOffer = <String>[];
      for (final template in sourceTemplates) {
        final existing = existingSpbTemplateForImport(
          template,
          destinationTemplates,
        );
        if (existing != null) {
          templateIds[template.id] = existing.id;
          fieldIds[template.id] = importedFieldIdsForExistingTemplate(
            template,
            existing,
          );
          continue;
        }
        final importedTemplateId = SpbWalletDatabase.makeId();
        if (template.categoryPath.isNotEmpty) {
          importedTemplateCategoryPaths.add(template.categoryPath);
        }
        final importedFieldIds = <String, String>{
          for (final field in template.fields)
            field.id: SpbWalletDatabase.makeId(),
        };
        templateIds[template.id] = importedTemplateId;
        fieldIds[template.id] = importedFieldIds;
        final importedFields = [
          for (final field in template.fields)
            SpbWalletTemplateFieldRecord(
              id: importedFieldIds[field.id]!,
              name: field.name,
              templateId: importedTemplateId,
              fieldTypeId: field.fieldTypeId,
            ),
        ];
        try {
          destination.saveTemplate(
            SpbWalletTemplateDraft(
              id: importedTemplateId,
              name: template.name,
              iconId: importedIconIds[template.iconId] ?? template.iconId,
              cardColor: template.cardColor,
              categoryPath: templateDestinationPath(template.categoryPath),
              fields: importedFields,
            ),
          );
        } catch (_) {
          destination.saveTemplate(
            SpbWalletTemplateDraft(
              id: importedTemplateId,
              name: template.name,
              iconId: SpbWalletDatabase.defaultCardIconId,
              cardColor: template.cardColor,
              categoryPath: templateDestinationPath(template.categoryPath),
              fields: importedFields,
            ),
          );
        }
        destinationTemplates.add(
          SpbWalletTemplateRecord(
            id: importedTemplateId,
            name: template.name,
            iconId: template.iconId,
            cardColor: template.cardColor,
            categoryPath: templateDestinationPath(template.categoryPath),
            fields: importedFields,
          ),
        );
        if (snapshot.cards.any((card) => card.templateId == template.id)) {
          templatesToOffer.add(importedTemplateId);
        }
      }
      if (importingFolder || importedTemplateCategoryPaths.isNotEmpty) {
        final sourcePaths = buildCategoryPathsById(
          snapshot.categories,
          idOf: (entry) => entry.id,
          parentIdOf: (entry) => entry.parentId,
          nameOf: (entry) => entry.name,
        );
        final sourceCategories = snapshot.categories.where((category) {
          final path = sourcePaths[category.id] ?? '';
          return inExportedFolder(path) ||
              importedTemplateCategoryPaths.any((templatePath) =>
                  templatePath == path || templatePath.startsWith('$path / '));
        }).toList()
          ..sort((first, second) => categoryParts(sourcePaths[first.id] ?? '')
              .length
              .compareTo(categoryParts(sourcePaths[second.id] ?? '').length));
        for (final category in sourceCategories) {
          final sourcePath = sourcePaths[category.id] ?? '';
          final path = templateDestinationPath(sourcePath);
          if (!inExportedFolder(sourcePath) &&
              existingCategoryPaths.contains(path)) {
            continue;
          }
          try {
            destination.createCategory(
              path,
              importedIconIds[category.iconId] ?? category.iconId,
              colorId: category.colorId,
            );
          } catch (_) {
            destination.ensureCategoryPath(path);
          }
        }
      }
      var importedCardCount = 0;
      var skippedAttachmentCount = 0;
      final incompatibleCards = <String>[
        for (final failure in snapshot.cardLoadFailures) failure.cardId,
      ];
      for (final card in snapshot.cards) {
        final importedTemplateId = templateIds[card.templateId];
        final importedFieldIds = fieldIds[card.templateId];
        if (importedTemplateId == null || importedFieldIds == null) {
          throw FormatException(
            'База несовместима: шаблон карточки «${card.title}» '
            'не удалось восстановить.',
          );
        }
        final importedCardIconId = importedIconIds[card.iconId] ?? card.iconId;
        final cardId = SpbWalletDatabase.makeId();
        final importedValues = {
          for (final entry in card.fieldValues.entries)
            if (importedFieldIds[entry.key] != null)
              importedFieldIds[entry.key]!: entry.value,
          for (final field in card.customFields)
            field['id'] as String: card.fieldValues[field['id']] ?? '',
        };
        try {
          destination.saveCard(
            SpbWalletCardDraft(
              id: cardId,
              title: card.title,
              description: card.description,
              categoryPath: importingFolder
                  ? importedFolderCategoryPath(
                      card.categoryPath,
                      exportedFolderPath,
                      destinationCategoryPath,
                    )
                  : destinationCategoryPath,
              templateId: importedTemplateId,
              customFields: card.customFields,
              fieldValues: importedValues,
              iconId: importedCardIconId,
              cardColor: card.cardColor,
              backgroundImageBase64: card.backgroundImageBase64,
              fieldOrder: [
                for (final id in card.fieldOrder)
                  if (importedFieldIds[id] != null)
                    importedFieldIds[id]!
                  else if (card.customFields.any((field) => field['id'] == id))
                    id,
              ],
              hiddenFieldIds: {
                for (final id in card.hiddenFieldIds)
                  if (importedFieldIds[id] != null)
                    importedFieldIds[id]!
                  else if (card.customFields.any((field) => field['id'] == id))
                    id,
              },
              modifiedAt: card.modifiedAt,
            ),
          );
        } catch (_) {
          try {
            destination.saveCard(
              SpbWalletCardDraft(
                id: cardId,
                title: card.title.isEmpty
                    ? 'Импортированная карточка'
                    : card.title,
                description: card.description,
                categoryPath: importingFolder
                    ? importedFolderCategoryPath(
                        card.categoryPath,
                        exportedFolderPath,
                        destinationCategoryPath,
                      )
                    : destinationCategoryPath,
                templateId: importedTemplateId,
                customFields: card.customFields,
                fieldValues: importedValues,
                iconId: importedCardIconId,
                cardColor: card.cardColor,
                modifiedAt: card.modifiedAt,
              ),
            );
          } catch (_) {
            incompatibleCards.add(card.title);
            continue;
          }
        }
        importedCardCount++;
        for (final attachment in card.attachments) {
          try {
            destination.saveAttachment(
              cardId: cardId,
              fileName: attachment.fileName,
              bytes: source.readAttachmentBytes(attachment.id),
            );
          } catch (_) {
            skippedAttachmentCount++;
          }
        }
      }
      if (snapshot.cards.isNotEmpty && importedCardCount == 0) {
        throw const FormatException(
          'База полностью несовместима: ни одну карточку импортировать не удалось.',
        );
      }
      if (snapshot.templates.isNotEmpty ||
          snapshot.cards.isNotEmpty ||
          snapshot.categories.isNotEmpty) {
        markVaultDirty();
      }
      final written = await writeBackSpbWallet();
      final updated = destination.loadSnapshot();
      setState(() => applySpbSnapshot(updated));
      commitSessionUndo(undoEntry);
      showSpbOperationMessage(
        written
            ? 'Импортировано карточек: $importedCardCount'
                '${incompatibleCards.isEmpty ? '' : ', несовместимых: ${incompatibleCards.length}'}'
                '${skippedAttachmentCount == 0 ? '' : ', пропущено вложений: $skippedAttachmentCount'}'
            : 'Карточки импортированы в рабочую копию, но исходный файл '
                'записать не удалось.',
      );
      if (templatesToOffer.isNotEmpty && mounted && unlocked) {
        unawaited(offerImportedTemplates(templatesToOffer, destination));
      }
    } catch (error) {
      if (undoEntry != null) {
        try {
          await destination.restoreUndoSnapshot(undoEntry.databaseSnapshot);
        } catch (_) {}
      }
      discardSessionUndo(undoEntry);
      showSpbOperationMessage('Не удалось импортировать базу: $error');
    } finally {
      source?.close(flush: false);
      if (temporary != null && temporary.existsSync()) {
        temporary.deleteSync();
      }
    }
  }

  Future<void> offerImportedTemplates(
      List<String> templateIds, SpbWalletDatabase destination) async {
    try {
      for (final id in templateIds) {
        if (!mounted || !unlocked || !identical(spbWallet, destination)) return;
        final template = templatesById[id];
        if (template == null) continue;
        final create = await showDialog<bool>(
          context: context,
          builder: (dialogContext) => AlertDialog(
            key: const Key('importedTemplateProposal'),
            title: const Text('Создать шаблон?'),
            content: Text('В базе не было шаблона «${template.displayName}». '
                'Карточки уже импортированы со всеми полями. '
                'Настроить и сохранить этот шаблон?'),
            actions: [
              TextButton(
                  key: const Key('skipImportedTemplate'),
                  onPressed: () => Navigator.pop(dialogContext, false),
                  child: const Text('Не сейчас')),
              FilledButton(
                  key: const Key('createImportedTemplate'),
                  onPressed: () => Navigator.pop(dialogContext, true),
                  child: const Text('Создать шаблон')),
            ],
          ),
        );
        if (!mounted || !unlocked || !identical(spbWallet, destination)) return;
        if (create == true) await openTemplateDialog(template: template);
      }
    } catch (error) {
      showSpbOperationMessage(
          'Карточки импортированы. Не удалось открыть шаблон: $error');
    }
  }

  void showSpbOperationMessage(String text, {Widget? action}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: action == null
              ? Text(text)
              : Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(text),
                    Align(alignment: Alignment.centerRight, child: action),
                  ],
                ),
          duration: Duration(seconds: action == null ? 3 : 20),
        ),
      );
  }

  void showWorkingCopySaveError(String failure) {
    if (!mounted) return;
    final wallet = spbWallet;
    final theme = Theme.of(context);
    showSpbOperationMessage(
      failure,
      action: wallet == null
          ? null
          : TextButton(
              style: TextButton.styleFrom(
                foregroundColor: theme.snackBarTheme.actionTextColor ??
                    theme.colorScheme.inversePrimary,
              ),
              onPressed: () => unawaited(saveWorkingCopyAs(wallet, failure)),
              child: const Text('Сохранить рабочую копию как…'),
            ),
    );
  }

  List<SecretItem> frequentItems() {
    final byId = {for (final item in items) item.id: item};
    final result = <SecretItem>[
      for (final id in recentlyOpenedItemIds)
        if (byId[id] != null) byId[id]!,
    ];
    final recentIds = result.map((item) => item.id).toSet();
    final previous = items
        .where((item) => item.hitCount > 0 && !recentIds.contains(item.id))
        .toList()
      ..sort((a, b) {
        final byHits = b.hitCount.compareTo(a.hitCount);
        return byHits == 0 ? a.title.compareTo(b.title) : byHits;
      });
    result.addAll(previous);
    return result;
  }

  CardTemplate? selectedSpbTemplate() {
    if (templates.isEmpty) return null;
    for (final template in templates) {
      if (template.id == selectedTemplateId &&
          (selectedTemplateFolder == null ||
              spbTemplateFolderFor(template) == selectedTemplateFolder)) {
        return template;
      }
    }
    if (selectedTemplateFolder != null) {
      return spbTemplatesInFolder(selectedTemplateFolder!, '').firstOrNull;
    }
    return templates.first;
  }

  List<(Widget, String, VoidCallback)> spbTasksForCurrentMode() {
    final t = skinTokens;
    final taskIconColor =
        t.isRetro ? const Color(0xff33434f) : t.onSurfaceVariant;
    final deleteIconColor = t.isRetro ? const Color(0xffc62828) : t.error;
    if (iconLibraryOpen) {
      return [
        (
          KeyedSubtree(
            key: const Key('managedIconUploadTaskIcon'),
            child: spbResourceIcon('icon_add_folder.png', 40),
          ),
          'Загрузить иконку',
          uploadManagedIcon,
        ),
        (
          KeyedSubtree(
            key: const Key('managedIconMoveTaskIcon'),
            child: spbResourceIcon('icon_folders.png', 40),
          ),
          'Переместить',
          moveSelectedManagedIcon,
        ),
        (
          Icon(
            Icons.delete_outline,
            key: const Key('managedIconDeleteTaskIcon'),
            size: 36,
            color: deleteIconColor,
          ),
          'Удалить',
          deleteSelectedManagedIcon,
        ),
        (
          Icon(
            Icons.palette_outlined,
            size: 36,
            color: taskIconColor,
          ),
          'Сменить тему',
          openSkinDialog,
        ),
        (
          Icon(
            Icons.logout,
            key: const Key('managedIconExitTaskIcon'),
            size: 36,
            color: taskIconColor,
          ),
          'Выйти',
          exitToPasswordPrompt,
        ),
      ];
    }
    if (mobileTemplatesOpen) {
      return [
        (
          spbResourceIcon('icon_add.png', 40),
          'Создать новый шаблон',
          () => openTemplateDialog(),
        ),
        (
          spbResourceIcon('icon_edit_fun_icon.png', 40),
          'Редактировать',
          editSelectedSpbTemplate,
        ),
        (spbResourceIcon('icon_import.png', 40), 'Импорт', importSpbTemplate),
        (
          spbResourceIcon('icon_share.png', 40),
          'Экспорт',
          exportSelectedSpbTemplate,
        ),
        (
          Icon(
            Icons.drive_folder_upload_outlined,
            key: const Key('templateLayoutTaskIcon'),
            size: 36,
            color: taskIconColor,
          ),
          'Папки шаблонов для новых баз',
          saveTemplateLayoutForNewVaults,
        ),
        (
          Icon(
            Icons.delete_outline,
            key: const Key('templateDeleteTaskIcon'),
            size: 36,
            color: deleteIconColor,
          ),
          'Удалить',
          deleteSelectedSpbTemplate,
        ),
        (
          spbResourceIcon('icon_save_enable.png', 40),
          spbWritePending ? 'Повторить сохранение' : 'Сохранить базу',
          saveVaultThroughExplorer,
        ),
        (
          Icon(
            Icons.palette_outlined,
            size: 36,
            color: taskIconColor,
          ),
          'Сменить тему',
          openSkinDialog,
        ),
        (
          Icon(Icons.logout, size: 36, color: taskIconColor),
          'Выйти',
          exitToPasswordPrompt,
        ),
      ];
    }
    return spbCardModeTasks();
  }

  /// Tasks of the cards mode, also shown on the narrow "База" tab.
  List<(Widget, String, VoidCallback)> spbCardModeTasks() {
    final t = skinTokens;
    final taskIconColor =
        t.isRetro ? const Color(0xff33434f) : t.onSurfaceVariant;
    final warningIconColor = t.isRetro ? const Color(0xffa65b00) : t.warning;
    return [
      if (walletLoadReport.hasIssues)
        (
          Icon(
            Icons.warning_amber_rounded,
            size: 36,
            color: warningIconColor,
          ),
          walletLoadReport.issues.length == cardLoadFailures.length
              ? 'Не удалось отобразить ${cardLoadFailures.length} карточек'
              : 'Ошибок загрузки: ${walletLoadReport.issues.length}',
          showCardLoadFailureReport,
        ),
      (
        Image.asset(
          'assets/branding/wallet_android.png',
          key: const Key('spbCreateWalletAppIcon'),
          width: 40,
          height: 40,
          cacheWidth: 128,
          fit: BoxFit.contain,
        ),
        'Создать базу',
        createNewVaultFromLogin,
      ),
      (
        spbResourceIcon('icon_import.png', 40),
        'Открыть базу',
        pickSpbWalletFile,
      ),
      (
        Icon(Icons.password_outlined, size: 36, color: taskIconColor),
        'Изменить пароль',
        openChangePasswordDialog,
      ),
      (
        spbResourceIcon('icon_add_card.png', 40),
        'Создать новую карточку',
        () => openItemDialog(initialCategory: selectedCategoryPath),
      ),
      (
        spbResourceIcon('icon_add_folder.png', 40),
        'Создать новую папку',
        () => openCategoryEditorDialog(
              folder: null,
              parentPath: selectedCategoryPath,
            ),
      ),
      (
        KeyedSubtree(
          key: const Key('spbArchiveTaskIcon'),
          child: spbResourceIcon('icon_sync_dropbox_small.png', 40),
        ),
        'Сделать архивную копию',
        createDatedArchiveCopy,
      ),
      (
        spbResourceIcon('icon_save_enable.png', 40),
        spbWritePending ? 'Повторить сохранение' : 'Сохранить базу',
        saveVaultThroughExplorer,
      ),
      (
        Icon(
          Icons.palette_outlined,
          size: 36,
          color: taskIconColor,
        ),
        'Сменить тему',
        openSkinDialog,
      ),
      (
        Icon(Icons.logout, size: 36, color: taskIconColor),
        'Выйти',
        exitToPasswordPrompt,
      ),
    ];
  }

  Future<void> showCardLoadFailureReport() async {
    final action = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Ошибок загрузки: ${walletLoadReport.issues.length}'),
        content: SizedBox(
          width: min(MediaQuery.sizeOf(context).width - 48, 620),
          child: ListView.separated(
            shrinkWrap: true,
            itemCount: walletLoadReport.issues.length,
            separatorBuilder: (_, __) => const Divider(),
            itemBuilder: (context, index) {
              final failure = walletLoadReport.issues[index];
              return ListTile(
                dense: true,
                leading: const Icon(Icons.error_outline),
                title: Text(
                  '${walletLoadIssueLabel(failure.kind)} ${failure.entityId}',
                ),
                subtitle: Text(
                  failure.reason,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                ),
              );
            },
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, 'backup'),
            child: const Text('Сохранить исходную базу'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, 'export'),
            child: const Text('Экспортировать исправные'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, 'repair'),
            child: const Text('Проверить и восстановить'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Закрыть'),
          ),
        ],
      ),
    );
    if (!mounted) return;
    if (action == 'export') {
      await exportSpbItems(items, suggestedName: 'readable-cards');
    } else if (action == 'backup') {
      await createDatedArchiveCopy();
    } else if (action == 'repair') {
      await repairCurrentWalletCompatibility();
    }
  }

  String walletLoadIssueLabel(WalletLoadIssueKind kind) => switch (kind) {
        WalletLoadIssueKind.card => 'Карточка',
        WalletLoadIssueKind.field => 'Поле',
        WalletLoadIssueKind.attachment => 'Вложение',
        WalletLoadIssueKind.category => 'Категория',
        WalletLoadIssueKind.template => 'Шаблон',
        WalletLoadIssueKind.icon => 'Иконка',
      };

  Widget buildSpbActionsPanel({bool desktop = false}) {
    if (desktop && !skinTokens.isRetro) return buildModernActionsPanel();
    final frequent = frequentItems();
    final query = spbSubmittedSearchQuery;
    final matchingFolders = spbMatchingFolderPaths(query);
    final matchingCards = spbMatchingCards(query);
    final foundCount = matchingFolders.length + matchingCards.length;
    Widget withHeading(Widget body) => Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            KeyedSubtree(
              key: const Key('spbManagementHeader'),
              child: spbSectionHeader('Управление'),
            ),
            Expanded(
              child: ScrollConfiguration(
                behavior:
                    ScrollConfiguration.of(context).copyWith(scrollbars: false),
                child: body,
              ),
            ),
          ],
        );
    if (desktop) {
      return spbRightPanel(
        Material(
          color: Colors.white,
          child: withHeading(Scrollbar(
            key: const Key('spbActionsPanelScrollbar'),
            controller: spbActionsPanelScrollController,
            thumbVisibility: true,
            trackVisibility: true,
            interactive: true,
            thickness: WorkspaceGeometry.actionsOverlayScrollbar,
            child: SingleChildScrollView(
              controller: spbActionsPanelScrollController,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  buildSpbActionGroup(
                    'Действие',
                    spbTasksForCurrentMode(),
                    shellStyle: true,
                    sectionExpanded: spbTasksExpanded,
                    onExpand: () => setState(() => spbTasksExpanded = true),
                    onCollapse: () => setState(() => spbTasksExpanded = false),
                  ),
                  buildSpbCollapsibleHeader(
                    'Найденные',
                    expanded: spbFoundExpanded,
                    onExpand: () => setState(() => spbFoundExpanded = true),
                    onCollapse: () => setState(() => spbFoundExpanded = false),
                    shellStyle: true,
                    trailing: Text(
                      '$foundCount',
                      key: const Key('spbFoundCount'),
                      style: const TextStyle(
                          fontSize: WorkspaceGeometry.fontSize + 2),
                    ),
                  ),
                  if (spbFoundExpanded && query.isNotEmpty)
                    buildSpbSearchResults(
                      matchingFolders,
                      matchingCards,
                    ),
                  if (spbFrequentExpanded)
                    buildSpbActionGroup(
                      'Последние',
                      [
                        for (final item in frequent.take(10))
                          (
                            spbSizedDataIcon(
                              itemIconId(item, templateFor(item.templateId)),
                              40,
                              fallbackColor: itemPictogramColor(
                                item,
                                templateFor(item.templateId),
                              ),
                            ),
                            item.title,
                            () => openFrequentCard(item),
                          ),
                      ],
                      shellStyle: true,
                      frequentRows: true,
                      sectionExpanded: true,
                      onExpand: () =>
                          setState(() => spbFrequentExpanded = true),
                      onCollapse: () =>
                          setState(() => spbFrequentExpanded = false),
                    )
                  else
                    buildSpbActionGroup(
                      'Последние',
                      const [],
                      shellStyle: true,
                      sectionExpanded: false,
                      onExpand: () =>
                          setState(() => spbFrequentExpanded = true),
                      onCollapse: () =>
                          setState(() => spbFrequentExpanded = false),
                    ),
                ],
              ),
            ),
          )),
        ),
      );
    }
    return spbRightPanel(
      withHeading(Scrollbar(
        key: const Key('spbMobileActionsScrollbar'),
        controller: spbMobileActionsScrollController,
        thumbVisibility: true,
        trackVisibility: true,
        interactive: true,
        thickness: WorkspaceGeometry.actionsOverlayScrollbar,
        child: SingleChildScrollView(
          controller: spbMobileActionsScrollController,
          child: Container(
            color: _spbRightPanel,
            padding: EdgeInsets.zero,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                buildSpbActionGroup(
                  'Действие',
                  spbTasksForCurrentMode(),
                  sectionExpanded: spbTasksExpanded,
                  onExpand: () => setState(() => spbTasksExpanded = true),
                  onCollapse: () => setState(() => spbTasksExpanded = false),
                ),
                buildSpbCollapsibleHeader(
                  'Найденные',
                  expanded: spbFoundExpanded,
                  onExpand: () => setState(() => spbFoundExpanded = true),
                  onCollapse: () => setState(() => spbFoundExpanded = false),
                  trailing: Text(
                    '$foundCount',
                    key: const Key('spbFoundCount'),
                    style: TextStyle(
                      fontSize: spbNarrowAndroid || spbWideAndroid
                          ? 2 +
                              WorkspaceGeometry.fontSize +
                              WorkspaceGeometry.androidActionFontIncrease
                          : WorkspaceGeometry.fontSize + 2,
                    ),
                  ),
                ),
                if (spbFoundExpanded && query.isNotEmpty)
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 180),
                    child: buildSpbSearchResults(
                      matchingFolders,
                      matchingCards,
                      controller: spbFoundScrollController,
                    ),
                  ),
                if (spbFrequentExpanded)
                  buildSpbActionGroup(
                    'Последние',
                    [
                      for (final item in frequent.take(10))
                        (
                          spbSizedDataIcon(
                            itemIconId(item, templateFor(item.templateId)),
                            40,
                            fallbackColor: itemPictogramColor(
                              item,
                              templateFor(item.templateId),
                            ),
                          ),
                          item.title,
                          () => openFrequentCard(item),
                        ),
                    ],
                    frequentRows: true,
                    sectionExpanded: true,
                    onExpand: () => setState(() => spbFrequentExpanded = true),
                    onCollapse: () =>
                        setState(() => spbFrequentExpanded = false),
                  )
                else
                  buildSpbActionGroup(
                    'Последние',
                    const [],
                    sectionExpanded: false,
                    onExpand: () => setState(() => spbFrequentExpanded = true),
                    onCollapse: () =>
                        setState(() => spbFrequentExpanded = false),
                  ),
              ],
            ),
          ),
        ),
      )),
    );
  }

  Widget spbRightPanel(Widget child) =>
      KeyedSubtree(key: const Key('spbRightWorkspace'), child: child);

  Widget wrapSpbLeftContextMenu(Widget child) {
    void openMenu(Offset position) {
      if (iconLibraryOpen) {
        unawaited(showSpbIconCreationMenu(position));
      } else if (mobileTemplatesOpen) {
        unawaited(showSpbTemplateCreationActions(position));
      } else {
        unawaited(showSpbCreationMenu(position, preferPopup: true));
      }
    }

    final target = GestureDetector(
      key: const Key('spbLeftWorkspace'),
      behavior: HitTestBehavior.translucent,
      onTapUp: (details) => openMenu(details.globalPosition),
      onSecondaryTapDown: (details) => openMenu(details.globalPosition),
      onLongPressStart: (details) => openMenu(details.globalPosition),
      child: child,
    );
    return target;
  }

  Future<void> showSpbTemplateCreationActions(Offset globalPosition) async {
    if (spbObjectMenuPointerActive) return;
    final overlay = Overlay.of(context).context.findRenderObject() as RenderBox;
    final selected = await showSkinMenu<String>(
      context: context,
      preferPopup: true,
      position: RelativeRect.fromRect(
        overlay.globalToLocal(globalPosition) & const Size(1, 1),
        Offset.zero & overlay.size,
      ),
      items: [
        const PopupMenuItem(
          key: Key('createTemplateCategoryRightContextAction'),
          value: 'category',
          child: ContextMenuLabel('Создать категорию',
              icon: Icons.create_new_folder_outlined),
        ),
        const PopupMenuItem(
          key: Key('createTemplateRightContextAction'),
          value: 'create',
          child:
              ContextMenuLabel('Создать шаблон', icon: Icons.note_add_outlined),
        ),
        const PopupMenuItem(
          key: Key('importTemplateRightContextAction'),
          value: 'import',
          child: ContextMenuLabel('Импортировать шаблон',
              icon: Icons.file_open_outlined),
        ),
      ],
    );
    if (!mounted) return;
    if (selected == 'category') {
      await editSpbTemplateFolder(null);
    } else if (selected == 'create') {
      await openTemplateDialog();
    } else if (selected == 'import') {
      await importSpbTemplate();
    }
  }

  Widget buildSpbSearchResults(
    List<String> matchingFolders,
    List<SecretItem> matchingCards, {
    ScrollController? controller,
  }) {
    final narrowAndroid = spbNarrowAndroid;
    final wideAndroid = spbWideAndroid;
    if (matchingFolders.isEmpty && matchingCards.isEmpty) {
      return SizedBox(
        height: 48,
        child: Center(
          child: Text(
            'Совпадений нет',
            key: const Key('spbNoSearchResults'),
            style: TextStyle(
              fontSize: narrowAndroid || wideAndroid
                  ? 17 + WorkspaceGeometry.androidActionFontIncrease
                  : 17,
            ),
          ),
        ),
      );
    }
    final results = ListView(
      key: const Key('spbSearchResults'),
      controller: controller,
      physics: controller == null ? const NeverScrollableScrollPhysics() : null,
      shrinkWrap: true,
      padding: EdgeInsets.zero,
      children: [
        for (final path in matchingFolders)
          buildSpbSearchResultRow(
            icon: spbSizedDataIcon(
              categoryIconsByPath[path] ?? defaultIconForCategoryPath(path),
              36,
              fallbackColor: categoryPictogramColor(categoryColorsByPath[path]),
            ),
            title: categoryParts(path).last,
            subtitle: 'Папка',
            onTap: () => openSpbFolder(path),
          ),
        for (final item in matchingCards)
          buildSpbSearchResultRow(
            icon: spbSizedDataIcon(
              itemIconId(item, templateFor(item.templateId)),
              36,
              fallbackColor: itemPictogramColor(
                item,
                templateFor(item.templateId),
              ),
            ),
            title: item.title,
            subtitle: item.category.trim().isEmpty
                ? 'Карточка'
                : 'Карточка • ${item.category}',
            onTap: () => openCardPreviewDialog(item, preserveSearch: true),
          ),
      ],
    );
    if (controller == null) return results;
    return Scrollbar(
      controller: controller,
      thumbVisibility: true,
      child: results,
    );
  }

  Widget buildSpbSearchResultRow({
    required Widget icon,
    required String title,
    required String subtitle,
    required VoidCallback onTap,
  }) {
    final narrowAndroid = spbNarrowAndroid;
    final wideAndroid = spbWideAndroid;
    final androidSpacing = narrowAndroid || wideAndroid;
    final iconSize = androidSpacing
        ? WorkspaceGeometry.narrowActionIcon
        : WorkspaceGeometry.actionIcon;
    final itemStyle = narrowAndroid || wideAndroid
        ? WorkspaceGeometry.enlargeActionText(
            WorkspaceGeometry.androidActionItemNameStyle)
        : WorkspaceGeometry.enlargeActionText(WorkspaceGeometry.itemNameStyle);
    final itemStrut = narrowAndroid || wideAndroid
        ? WorkspaceGeometry.enlargeActionStrut(
            WorkspaceGeometry.androidActionItemNameStrut)
        : WorkspaceGeometry.enlargeActionStrut(WorkspaceGeometry.itemNameStrut);
    final bodyStrut = narrowAndroid || wideAndroid
        ? WorkspaceGeometry.enlargeActionStrut(
            WorkspaceGeometry.androidActionBodyStrut)
        : WorkspaceGeometry.enlargeActionStrut(WorkspaceGeometry.bodyStrut);
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.only(left: 14, right: 6),
        child: Row(
          children: [
            SizedBox.square(
              key: ValueKey('spbFoundIcon-$title'),
              dimension: iconSize,
              child: FittedBox(fit: BoxFit.contain, child: icon),
            ),
            const SizedBox(width: WorkspaceGeometry.actionIconGap),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: itemStyle,
                    strutStyle: itemStrut,
                  ),
                  Text(
                    subtitle,
                    strutStyle: bodyStrut,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: const Color(0xff5f5f5f),
                      fontSize: narrowAndroid || wideAndroid
                          ? 2 +
                              WorkspaceGeometry.fontSize +
                              WorkspaceGeometry.androidActionFontIncrease
                          : WorkspaceGeometry.fontSize + 2,
                      height: narrowAndroid || wideAndroid
                          ? WorkspaceGeometry.narrowLineHeight /
                              (WorkspaceGeometry.fontSize +
                                  WorkspaceGeometry.androidActionFontIncrease)
                          : WorkspaceGeometry.lineHeight /
                              WorkspaceGeometry.fontSize,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget buildSpbCollapsibleHeader(
    String title, {
    required bool expanded,
    required VoidCallback onExpand,
    required VoidCallback onCollapse,
    bool shellStyle = false,
    Widget? trailing,
  }) {
    final narrowAndroid = spbNarrowAndroid;
    final wideAndroid = spbWideAndroid;
    final collapseSize = narrowAndroid || wideAndroid
        ? WorkspaceGeometry.narrowCollapseSize
        : WorkspaceGeometry.collapseSize;
    return WorkspaceSectionBar(
      key: ValueKey('spbActionHeader-$title'),
      label: title,
      selected: expanded,
      showBottomBorder: true,
      leading: title == 'Последние'
          ? buildIconsModeImage()
          : spbResourceIcon(
              title == 'Найденные' ? 'icon_templates.png' : 'icon_wallets.png',
              WorkspaceGeometry.sectionIcon),
      trailing: Row(mainAxisSize: MainAxisSize.min, children: [
        if (trailing != null) trailing,
        SizedBox(
          width: collapseSize,
          height: collapseSize,
          child: Tooltip(
            message: expanded ? 'Свернуть' : 'Развернуть',
            child: InkWell(
              key: ValueKey(
                expanded ? 'spbCollapse$title' : 'spbExpand$title',
              ),
              onTap: expanded ? onCollapse : onExpand,
              child: Center(
                child: Icon(
                  expanded ? Icons.arrow_drop_up : Icons.arrow_drop_down,
                  size: collapseSize,
                  color: const Color(0xff168bd2),
                  shadows: const [
                    Shadow(
                      color: Color(0xb3ffffff),
                      offset: Offset(0, -1),
                      blurRadius: 0.5,
                    ),
                    Shadow(
                      color: Color(0xff075582),
                      offset: Offset(0, 1.5),
                      blurRadius: 1,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ]),
    );
  }

  Widget buildSpbActionGroup(
    String title,
    List<(Widget, String, VoidCallback)> actions, {
    bool expand = false,
    bool shellStyle = false,
    bool? sectionExpanded,
    VoidCallback? onExpand,
    VoidCallback? onCollapse,
    ScrollController? scrollController,
    bool frequentRows = false,
  }) {
    final narrowAndroid = spbNarrowAndroid;
    final wideAndroid = spbWideAndroid;
    final androidSpacing = narrowAndroid || wideAndroid;
    // Retro draws "Последние" rows like "Действие" rows: icon, font and row
    // spacing (owner decision, 29.10.2026).
    final taskSized =
        title == 'Действие' || (frequentRows && skinTokens.isRetro);
    final itemRows = frequentRows && !taskSized;
    final taskFontIncrease =
        (androidSpacing || isDesktopTargetPlatform) && taskSized ? 1.0 : 0.0;
    // Task icons of "Действие" are 20 % larger than other panel icons.
    final actionIconSize = (androidSpacing
            ? WorkspaceGeometry.narrowActionIcon
            : WorkspaceGeometry.actionIcon) *
        (taskSized ? 1.2 : 1.0);
    final minimumRowHeight = androidSpacing
        ? WorkspaceGeometry.narrowRowHeight
        : WorkspaceGeometry.rowHeight;
    final header = sectionExpanded == null
        ? Container(
            height: WorkspaceGeometry.headerHeight,
            padding: const EdgeInsets.only(left: 14, right: 3.5),
            alignment: Alignment.centerLeft,
            decoration: BoxDecoration(
              gradient: const LinearGradient(
                colors: [Color(0xffa9c9e3), Color(0xffe9f1f8)],
              ),
              border: shellStyle
                  ? const Border(bottom: BorderSide(color: _spbBorder))
                  : null,
            ),
            child: Text(
              title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: narrowAndroid || wideAndroid
                  ? WorkspaceGeometry.enlargeActionText(
                      WorkspaceGeometry.androidActionHeadingStyle,
                      increase: 2 + taskFontIncrease)
                  : WorkspaceGeometry.enlargeActionText(
                      WorkspaceGeometry.headingStyle,
                      increase: 2 + taskFontIncrease),
            ),
          )
        : buildSpbCollapsibleHeader(
            title,
            expanded: sectionExpanded,
            onExpand: onExpand!,
            onCollapse: onCollapse!,
            shellStyle: shellStyle,
          );
    if (sectionExpanded == false) return header;
    final actionTiles = [
      if (frequentRows) const SizedBox(height: WorkspaceGeometry.frequentTop),
      for (final action in actions)
        LayoutBuilder(
          builder: (context, constraints) {
            final textWidth = max(
              1.0,
              constraints.maxWidth -
                  WorkspaceGeometry.actionIconLeft -
                  actionIconSize -
                  WorkspaceGeometry.actionIconGap -
                  6,
            );
            final rowTextStyle = narrowAndroid || wideAndroid
                ? (itemRows
                    ? WorkspaceGeometry.enlargeActionText(
                        WorkspaceGeometry.androidActionItemNameStyle)
                    : WorkspaceGeometry.enlargeActionText(
                        WorkspaceGeometry.androidActionBodyStyle,
                        increase: 2 + taskFontIncrease))
                : (itemRows
                    ? WorkspaceGeometry.enlargeActionText(
                        WorkspaceGeometry.itemNameStyle)
                    : WorkspaceGeometry.enlargeActionText(
                        WorkspaceGeometry.bodyStyle,
                        increase: 2 + taskFontIncrease));
            final rowStrutStyle = narrowAndroid || wideAndroid
                ? (itemRows
                    ? WorkspaceGeometry.enlargeActionStrut(
                        WorkspaceGeometry.androidActionItemNameStrut)
                    : WorkspaceGeometry.enlargeActionStrut(
                        WorkspaceGeometry.androidActionBodyStrut,
                        increase: 2 + taskFontIncrease))
                : (itemRows
                    ? WorkspaceGeometry.enlargeActionStrut(
                        WorkspaceGeometry.itemNameStrut)
                    : WorkspaceGeometry.enlargeActionStrut(
                        WorkspaceGeometry.bodyStrut,
                        increase: 2 + taskFontIncrease));
            final textStyle =
                DefaultTextStyle.of(context).style.merge(rowTextStyle);
            final painter = TextPainter(
              text: TextSpan(text: action.$2, style: textStyle),
              textDirection: Directionality.of(context),
              textScaler: MediaQuery.textScalerOf(context),
              strutStyle: rowStrutStyle,
            )..layout(maxWidth: textWidth);
            final rowHeight = max(
              actionIconSize,
              max(minimumRowHeight, painter.height),
            );
            painter.dispose();
            return InkWell(
              onTap: action.$3,
              child: SizedBox(
                height: rowHeight,
                child: Padding(
                  padding: const EdgeInsets.only(left: 14, right: 6),
                  child: Row(
                    children: [
                      SizedBox.square(
                        key: ValueKey('spbActionIcon-${action.$2}'),
                        dimension: actionIconSize,
                        child: FittedBox(
                          fit: BoxFit.contain,
                          child: action.$1,
                        ),
                      ),
                      const SizedBox(width: WorkspaceGeometry.actionIconGap),
                      Expanded(
                        child: Text(
                          action.$2,
                          strutStyle: rowStrutStyle,
                          style: rowTextStyle,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            );
          },
        ),
    ];
    if (expand) {
      final scrollable = SingleChildScrollView(
        key: const Key('frequentCardsScroll'),
        controller: scrollController,
        child: Container(
          color: Colors.white,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: actionTiles,
          ),
        ),
      );
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          header,
          Expanded(
            child: scrollController == null
                ? scrollable
                : Scrollbar(
                    controller: scrollController,
                    thumbVisibility: true,
                    child: scrollable,
                  ),
          ),
        ],
      );
    }
    final content = Container(
      color: Colors.white,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [header, ...actionTiles],
      ),
    );
    return content;
  }

  String get selectedVaultTitle {
    final path = spbWalletDisplayPath ?? spbWalletPath;
    String withoutSwlExtension(String name) =>
        name.replaceFirst(RegExp(r'\.swl$', caseSensitive: false), '');
    if (path != null && path.isNotEmpty) {
      if (path.startsWith('content://')) {
        final name = vaultNameController.text.trim();
        return name.isEmpty ? 'база' : withoutSwlExtension(name);
      }
      return withoutSwlExtension(_vaultTitleFromPath(path));
    }
    if (recentVaults.isNotEmpty) {
      return withoutSwlExtension(recentVaults.first.title);
    }
    return 'файл не выбран';
  }

  String? get selectedVaultModifiedText {
    final path = spbWalletPath;
    if (path == null || path.isEmpty) return null;
    try {
      final file = File(path);
      if (!file.existsSync()) return null;
      final modified = file.lastModifiedSync().toLocal();
      String two(int value) => value.toString().padLeft(2, '0');
      return '${two(modified.day)}.${two(modified.month)}.'
          '${two(modified.year % 100)} ${two(modified.hour)}.'
          '${two(modified.minute)}';
    } on FileSystemException {
      return null;
    }
  }

  void insertPasswordText(String value) {
    final nextText = '${passwordController.text}$value';
    passwordController.value = TextEditingValue(
      text: nextText,
      selection: TextSelection.collapsed(offset: nextText.length),
    );
    passwordFocusNode.requestFocus();
  }

  void backspacePassword() {
    final text = passwordController.text;
    if (text.isNotEmpty) {
      final nextText = text.substring(0, text.length - 1);
      passwordController.value = TextEditingValue(
        text: nextText,
        selection: TextSelection.collapsed(offset: nextText.length),
      );
    }
    passwordFocusNode.requestFocus();
  }

  void clearPassword() {
    passwordController.clear();
    passwordFocusNode.requestFocus();
  }

  void showLoginPasswordHint() {
    if (loginHintVisible) return;
    final path = spbWalletPath;
    final hint = path == null || path.isEmpty
        ? ''
        : SpbWalletDatabase.readPasswordHint(path);
    setState(() {
      loginPasswordHint = hint.trim().isEmpty ? 'Подсказка не задана.' : hint;
      loginHintVisible = true;
    });
  }

  void hideLoginPasswordHint() {
    if (!loginHintVisible) return;
    setState(() => loginHintVisible = false);
  }

  Future<void> clearClipboardSilently() async {
    try {
      await SecureClipboardService.clear();
    } on MissingPluginException {
      // Widget tests and unsupported targets do not provide clipboard access.
    } on PlatformException {
      // Shutdown and automatic locking must continue if clipboard access is
      // temporarily unavailable.
    }
  }

  Future<void> exitApplication() async {
    if (exitInProgress || _savingWorkingCopy) return;
    exitInProgress = true;
    try {
      lockedExitTimer?.cancel();
      lockedExitTimer = null;
      lockedExitCountdownTimer?.cancel();
      lockedExitCountdownTimer = null;
      purgeSessionTrashFromDatabase();
      persistVaultState();
      final saved = spbWallet == null || await writeBackSpbWallet(force: true);
      if (!saved) return;
      await clearClipboardSilently();
      passwordController.clear();
      confirmController.clear();
      clearSessionUndoHistory();
      spbWallet?.close(flush: false);
      spbWallet = null;
      if (isDesktopFilePlatform) activeDesktopVaultPath = null;
      vaultDirty = false;
      spbWritePending = false;
      spbWalletPath = null;
      spbWalletUri = null;
      spbWalletDisplayPath = null;

      if (widget.onExitRequested != null) {
        await widget.onExitRequested!();
        return;
      }
      if (defaultTargetPlatform == TargetPlatform.android) {
        await SystemNavigator.pop();
        return;
      }
      if (defaultTargetPlatform == TargetPlatform.iOS) {
        // iOS does not allow an application to terminate itself. Dismiss the
        // Flutter controller when the host permits it; otherwise leave no open
        // vault/session visible after the completed save.
        if (mounted) {
          Navigator.of(
            context,
            rootNavigator: true,
          ).popUntil((route) => route.isFirst);
          setState(() {
            unlocked = false;
            entryMode = EntryMode.openSwl;
            mobileTemplatesOpen = false;
            iconLibraryOpen = false;
            mobilePane = 0;
            selectedItemId = null;
            selectedItemIds.clear();
            revealed.clear();
          });
        }
        await SystemNavigator.pop(animated: true);
        return;
      }
      exit(0);
    } catch (error) {
      if (mounted) {
        showWorkingCopySaveError(
          'Программа не закрыта: не удалось завершить сохранение базы: $error',
        );
      }
    } finally {
      // Desktop/Android normally terminate immediately. Resetting the guard is
      // important for failed exits and for iOS hosts that keep the root view.
      exitInProgress = false;
    }
  }

  void ensureLockedExitTimer() {
    final remaining = const Duration(minutes: 5) -
        DateTime.now().difference(lastUserActivityAt);
    lockedExitTimer ??= Timer(
      remaining.isNegative ? Duration.zero : remaining,
      () => unawaited(exitApplication()),
    );
  }

  void recordLockedUserActivity() {
    if (unlocked) return;
    lastUserActivityAt = DateTime.now();
    lockedExitTimer?.cancel();
    lockedExitTimer = Timer(
      const Duration(minutes: 5),
      () => unawaited(exitApplication()),
    );
  }

  void recordAppWideUserActivity() {
    if (unlocked) {
      recordUserActivity();
    } else {
      recordLockedUserActivity();
    }
  }

  void ensureInactivityTimer() {
    inactivityTimer ??= Timer(
      const Duration(minutes: 2, seconds: 45),
      showInactivityWarning,
    );
  }

  void recordUserActivity() {
    if (!unlocked || closingForInactivity || inactivityWarningVisible) return;
    lastUserActivityAt = DateTime.now();
    inactivityTimer?.cancel();
    inactivityTimer = Timer(
      const Duration(minutes: 2, seconds: 45),
      showInactivityWarning,
    );
  }

  Future<void> showInactivityWarning() async {
    if (!mounted ||
        inactivityWarningVisible ||
        closingForInactivity ||
        _savingWorkingCopy) {
      return;
    }
    inactivityTimer?.cancel();
    inactivityTimer = null;
    inactivityWarningVisible = true;
    final remaining = const Duration(minutes: 3) -
        DateTime.now().difference(lastUserActivityAt);
    if (remaining <= Duration.zero) {
      inactivityWarningVisible = false;
      await closeAfterInactivity();
      return;
    }
    inactivitySecondsRemaining = max(
      1,
      min(15, (remaining.inMilliseconds / 1000).ceil()),
    );
    StateSetter? updateDialog;
    inactivityCountdownTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      inactivitySecondsRemaining--;
      updateDialog?.call(() {});
      if (inactivitySecondsRemaining <= 0) {
        inactivityCountdownTimer?.cancel();
        final route = inactivityWarningRoute;
        if (route != null && route.isActive) {
          route.navigator?.removeRoute(route, false);
        }
      }
    });
    final continued = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) {
          inactivityWarningRoute = ModalRoute.of<bool>(dialogContext);
          updateDialog = setDialogState;
          if (!WalletSkinTokens.of(context).isRetro) {
            return buildModernInactivityDialog(context, dialogContext);
          }
          return Dialog(
            shape: skinDialogShape(context),
            clipBehavior: WalletSkinTokens.of(context).isRetro
                ? Clip.none
                : Clip.antiAlias,
            child: SizedBox(
              width: 440,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    height: 48,
                    alignment: Alignment.centerLeft,
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    decoration: skinDialogHeaderDecoration(context),
                    child: const Text(
                      'Предупреждение',
                      style: TextStyle(fontSize: 18),
                    ),
                  ),
                  Container(
                    width: double.infinity,
                    color: skinDialogBackground(context),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 22,
                      vertical: 24,
                    ),
                    child: Text(
                      'Хранилище будет заблокировано через '
                      '$inactivitySecondsRemaining секунд',
                      textAlign: TextAlign.center,
                      style: const TextStyle(fontSize: 20),
                    ),
                  ),
                  Container(
                    height: 64,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 7,
                    ),
                    decoration: skinDialogFooterDecoration(context),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.end,
                      children: [
                        SpbGradientActionButton(
                          key: const Key('inactivityContinueButton'),
                          icon: Icons.play_arrow,
                          tooltip: 'Продолжить работу',
                          colors: const [Color(0xff5bc96d), Color(0xff08772f)],
                          onTap: () => Navigator.of(dialogContext).pop(true),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
    inactivityWarningRoute = null;
    inactivityCountdownTimer?.cancel();
    inactivityCountdownTimer = null;
    inactivityWarningVisible = false;
    if (continued == true && mounted) {
      setState(() {
        mobilePane = 0;
      });
      recordUserActivity();
    } else {
      await closeAfterInactivity();
    }
  }

  Future<void> closeAfterInactivity() async {
    if (!mounted ||
        !unlocked ||
        closingForInactivity ||
        exitInProgress ||
        _savingWorkingCopy) {
      return;
    }
    closingForInactivity = true;
    final lockDeadline = lastUserActivityAt.add(const Duration(minutes: 3));
    final lockedAt =
        lockDeadline.isBefore(DateTime.now()) ? lockDeadline : DateTime.now();
    inactivityTimer?.cancel();
    inactivityTimer = null;
    final warning = inactivityWarningRoute;
    if (warning != null && warning.isActive) {
      warning.navigator?.removeRoute(warning, false);
    }
    final saved = await saveBeforeInactivityLock();
    if (!saved) {
      closingForInactivity = false;
      recordUserActivity();
      return;
    }
    await clearClipboardSilently();
    clearSessionUndoHistory();
    spbWallet?.close(flush: vaultDirty);
    spbWallet = null;
    if (isDesktopFilePlatform) activeDesktopVaultPath = null;
    vaultDirty = false;
    spbWritePending = false;
    passwordController.clear();
    confirmController.clear();
    revealed.clear();
    if (!mounted) return;
    Navigator.of(
      context,
      rootNavigator: true,
    ).popUntil((route) => route.isFirst);
    setState(() {
      unlocked = false;
      entryMode = EntryMode.openSwl;
      mobilePane = 0;
      message = null;
      closingForInactivity = false;
    });
    lastUserActivityAt = lockedAt;
    // A background app may not build the password screen until it resumes.
    // Start the exit timer here rather than depending on that next frame.
    ensureLockedExitTimer();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) passwordFocusNode.requestFocus();
    });
  }

  Future<bool> saveBeforeInactivityLock() async {
    try {
      if (await saveEditorForInactivity?.call() != false) {
        purgeSessionTrashFromDatabase();
        persistVaultState();
        return await writeBackSpbWallet();
      }
    } catch (_) {
      // Leave the vault open if the editor or the vault could not be saved.
    }
    showSpbOperationMessage(
      'Автоблокировка отменена: не удалось сохранить изменения.',
    );
    return false;
  }

  Future<bool> showVaultEditor<T, S extends State<StatefulWidget>>({
    required Widget Function(BuildContext, GlobalKey<S>) builder,
    required T? Function(S) draft,
    required Future<bool> Function(T) persist,
    bool barrierDismissible = true,
  }) async {
    final key = GlobalKey<S>();
    final savingOnTimeout = ValueNotifier(false);
    Future<bool>? saving;

    Future<bool> saveForInactivity() async {
      final pending = saving;
      if (pending != null) return pending;
      final editor = key.currentState;
      final route = editor == null ? null : ModalRoute.of(editor.context);
      if (editor == null || route == null || !route.isActive) return true;
      if (!route.isCurrent) return false;
      final value = draft(editor);
      if (value == null) return false;
      savingOnTimeout.value = true;
      FocusScope.of(editor.context).unfocus();
      try {
        final operation = persist(value);
        saving = operation;
        if (!await operation) return false;
        // The result was persisted here. Complete the dialog without a second
        // save, while keeping an invalid or failed draft open for correction.
        if (route.isActive) route.navigator?.removeRoute(route);
        return true;
      } finally {
        saving = null;
        if (route.isActive) savingOnTimeout.value = false;
      }
    }

    saveEditorForInactivity = saveForInactivity;
    try {
      final result = await showDialog<T>(
        context: context,
        barrierDismissible: barrierDismissible,
        builder: (context) => ValueListenableBuilder(
          valueListenable: savingOnTimeout,
          builder: (context, busy, child) => PopScope(
            canPop: !busy,
            child: AbsorbPointer(absorbing: busy, child: child),
          ),
          child: builder(context, key),
        ),
      );
      if (result != null && mounted && unlocked) {
        saving ??= persist(result);
        return await saving!;
      }
      return false;
    } finally {
      if (identical(saveEditorForInactivity, saveForInactivity)) {
        saveEditorForInactivity = null;
      }
      savingOnTimeout.dispose();
    }
  }

  Widget passwordKey({
    required String label,
    required VoidCallback onPressed,
    Widget? child,
    String? tooltip,
    bool selected = false,
    Color top = const Color(0xff2483bc),
    Color bottom = const Color(0xff07436c),
    double fontSize = 34,
    FontWeight fontWeight = FontWeight.w500,
    double height = 62,
    double minimumHeight = 48,
    Key? key,
    SkinKeyRole role = SkinKeyRole.character,
  }) {
    final t = skinTokens;
    if (!t.isRetro) {
      return modernPasswordKey(
        t,
        label: label,
        onPressed: onPressed,
        child: child,
        tooltip: tooltip,
        selected: selected,
        fontSize: fontSize,
        fontWeight: fontWeight,
        height: max(height, minimumHeight),
        key: key,
        role: role,
      );
    }
    final button = SizedBox(
      height: max(height, minimumHeight),
      child: Material(
        key: key,
        color: Colors.transparent,
        child: Ink(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [top, bottom],
            ),
            border: Border.all(
              color:
                  selected ? const Color(0xffffdc58) : const Color(0xff5c6870),
              width: selected ? 2 : 1,
            ),
            borderRadius: BorderRadius.circular(3),
            boxShadow: [
              const BoxShadow(
                color: Color(0x33000000),
                offset: Offset(0, 2),
                blurRadius: 2,
              ),
              if (selected)
                const BoxShadow(
                  color: Color(0x99ffdc58),
                  blurRadius: 5,
                ),
            ],
          ),
          child: InkWell(
            onTap: onPressed,
            borderRadius: BorderRadius.circular(3),
            child: Center(
              child: child ??
                  (label == '⌫'
                      ? BackspaceGlyph(
                          size: fontSize,
                          color: Colors.white,
                          shadow: const Shadow(
                              color: Colors.black45, offset: Offset(1, 1)),
                        )
                      : Text(
                          label,
                          style: TextStyle(
                            color: Colors.white,
                            fontSize: fontSize,
                            height: 1,
                            fontWeight: fontWeight,
                            shadows: const [
                              Shadow(
                                  color: Colors.black45, offset: Offset(1, 1)),
                            ],
                          ),
                        )),
            ),
          ),
        ),
      ),
    );
    return Semantics(
      button: true,
      label: tooltip ?? label,
      child: tooltip == null
          ? button
          : Tooltip(
              message: tooltip,
              excludeFromSemantics: true,
              child: button,
            ),
    );
  }

  Widget keypadRow(List<Widget> children) => Row(
        children: [
          for (var index = 0; index < children.length; index++) ...[
            if (index > 0) const SizedBox(width: 5),
            Expanded(child: children[index]),
          ],
        ],
      );

  void selectVirtualKeyboardMode(VirtualKeyboardMode mode) {
    setState(() => virtualKeyboardMode = mode);
    passwordFocusNode.requestFocus();
  }

  Future<void> editNewPassword(
      TextEditingController target, String title, VoidCallback changed) async {
    final value = await showDialog<String>(
      context: context,
      builder: (_) => _PasswordKeypadDialog(
        initialValue: target.text,
        title: title,
        buildKeyboard: (entry) => Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: skinTokens.isRetro ? null : skinTokens.keyboardBase,
                borderRadius: BorderRadius.circular(16),
              ),
              child: buildPasswordKeyboard(
                redTop: const Color(0xffd32b31),
                redBottom: const Color(0xff7f0609),
                mode: entry.mode,
                insert: entry.insert,
                backspace: entry.backspace,
                clear: entry.clear,
                focus: entry.focusNode.requestFocus,
              ),
            ),
            const SizedBox(height: 6),
            keypadRow([
              for (final (mode, label, key) in [
                (VirtualKeyboardMode.uppercase, 'ABC', 'keypadModeUppercase'),
                (VirtualKeyboardMode.lowercase, 'abc', 'keypadModeLowercase'),
                (VirtualKeyboardMode.numeric, '123', 'keypadModeNumeric'),
                (VirtualKeyboardMode.symbols, '#!?', 'keypadModeSymbols'),
              ])
                passwordKey(
                  key: Key(key),
                  role: SkinKeyRole.mode,
                  label: label,
                  selected: entry.mode == mode,
                  fontSize: 23,
                  top: const Color(0xffb96b25),
                  bottom: const Color(0xff6d3107),
                  onPressed: () => entry.selectMode(mode),
                ),
            ]),
          ],
        ),
        buildConfirm: (confirm) => passwordKey(
          key: const Key('passwordKeypadConfirm'),
          label: 'Подтвердить пароль',
          tooltip: 'Подтвердить пароль',
          height: 48,
          minimumHeight: 48,
          top: const Color(0xffffdc58),
          bottom: const Color(0xffc58a00),
          role: SkinKeyRole.hint,
          onPressed: confirm,
          child: const Icon(Icons.check, color: Color(0xff43a047), size: 30),
        ),
      ),
    );
    if (value == null || !mounted) return;
    target.value = TextEditingValue(
      text: value,
      selection: TextSelection.collapsed(offset: value.length),
    );
    changed();
  }

  Widget buildPasswordKeyboard({
    required Color redTop,
    required Color redBottom,
    VirtualKeyboardMode? mode,
    ValueChanged<String>? insert,
    VoidCallback? backspace,
    VoidCallback? clear,
    VoidCallback? focus,
  }) {
    mode ??= virtualKeyboardMode;
    insert ??= insertPasswordText;
    backspace ??= backspacePassword;
    clear ??= clearPassword;
    focus ??= passwordFocusNode.requestFocus;
    if (mode == VirtualKeyboardMode.symbols) {
      Widget symbolKey(String symbol) => passwordKey(
            key: Key('keypadSymbol$symbol'),
            label: symbol,
            height: 42,
            minimumHeight: 42,
            fontSize: 25,
            onPressed: () => insert!(symbol),
          );

      return Column(
        children: [
          keypadRow([
            for (final symbol in [
              '+',
              '×',
              '÷',
              '=',
              '/',
              '_',
              '<',
              '>',
              '[',
              ']',
            ])
              symbolKey(symbol),
          ]),
          const SizedBox(height: 2),
          keypadRow([
            for (final symbol in [
              '!',
              '@',
              '#',
              r'$',
              '%',
              '^',
              '&',
              '*',
              '(',
              ')',
            ])
              symbolKey(symbol),
          ]),
          const SizedBox(height: 2),
          keypadRow([
            passwordKey(
              key: const Key('keypadSymbolsPage'),
              role: SkinKeyRole.service,
              label: '1/2',
              height: 42,
              minimumHeight: 42,
              fontSize: 18,
              onPressed: focus,
            ),
            for (final symbol in ['-', "'", '"', ':', ';', ',', '?'])
              symbolKey(symbol),
            passwordKey(
              key: const Key('keypadBackspace'),
              label: '⌫',
              tooltip: 'Удалить символ',
              height: 42,
              minimumHeight: 42,
              fontSize: 22,
              top: redTop,
              role: SkinKeyRole.service,
              bottom: redBottom,
              onPressed: backspace,
            ),
          ]),
        ],
      );
    }

    if (mode != VirtualKeyboardMode.numeric) {
      final uppercase = mode == VirtualKeyboardMode.uppercase;
      Widget letterKey(String baseLetter) {
        final letter = uppercase ? baseLetter : baseLetter.toLowerCase();
        return passwordKey(
          key: Key('keypadLetter$letter'),
          label: letter,
          height: 42,
          minimumHeight: 42,
          fontSize: 24,
          onPressed: () => insert!(letter),
        );
      }

      return Column(
        children: [
          keypadRow([
            for (final letter in [
              'Q',
              'W',
              'E',
              'R',
              'T',
              'Y',
              'U',
              'I',
              'O',
              'P',
            ])
              letterKey(letter),
          ]),
          const SizedBox(height: 2),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 24),
            child: keypadRow([
              for (final letter in [
                'A',
                'S',
                'D',
                'F',
                'G',
                'H',
                'J',
                'K',
                'L',
              ])
                letterKey(letter),
            ]),
          ),
          const SizedBox(height: 2),
          keypadRow([
            passwordKey(
              key: const Key('keypadClear'),
              label: 'CLR',
              tooltip: 'Очистить',
              height: 42,
              minimumHeight: 42,
              fontSize: 17,
              top: redTop,
              role: SkinKeyRole.service,
              bottom: redBottom,
              onPressed: clear,
            ),
            for (final letter in ['Z', 'X', 'C', 'V', 'B', 'N', 'M'])
              letterKey(letter),
            passwordKey(
              key: const Key('keypadBackspace'),
              label: '⌫',
              tooltip: 'Удалить символ',
              height: 42,
              minimumHeight: 42,
              fontSize: 22,
              top: redTop,
              role: SkinKeyRole.service,
              bottom: redBottom,
              onPressed: backspace,
            ),
          ]),
        ],
      );
    }

    return Column(
      children: [
        keypadRow([
          for (final digit in ['1', '2', '3'])
            passwordKey(
              key: Key('keypad$digit'),
              label: digit,
              onPressed: () => insert!(digit),
            ),
        ]),
        const SizedBox(height: 5),
        keypadRow([
          for (final digit in ['4', '5', '6'])
            passwordKey(
              key: Key('keypad$digit'),
              label: digit,
              onPressed: () => insert!(digit),
            ),
        ]),
        const SizedBox(height: 5),
        keypadRow([
          for (final digit in ['7', '8', '9'])
            passwordKey(
              key: Key('keypad$digit'),
              label: digit,
              onPressed: () => insert!(digit),
            ),
        ]),
        const SizedBox(height: 5),
        keypadRow([
          passwordKey(
            key: const Key('keypadClear'),
            label: 'CLR',
            tooltip: 'Очистить',
            fontSize: 29,
            top: redTop,
            role: SkinKeyRole.service,
            bottom: redBottom,
            onPressed: clear,
          ),
          passwordKey(
            key: const Key('keypad0'),
            label: '0',
            onPressed: () => insert!('0'),
          ),
          passwordKey(
            key: const Key('keypadBackspace'),
            label: '⌫',
            tooltip: 'Удалить символ',
            fontSize: 31,
            top: redTop,
            role: SkinKeyRole.service,
            bottom: redBottom,
            onPressed: backspace,
          ),
        ]),
      ],
    );
  }

  /// The password window keeps its 562 × 642 (702 with a message) design
  /// and is drawn at 75 % on Windows, Linux and macOS. Phones and tablets
  /// keep full size for touch.
  double get passwordWindowScale => switch (defaultTargetPlatform) {
        TargetPlatform.windows ||
        TargetPlatform.linux ||
        TargetPlatform.macOS =>
          0.75,
        _ => 1.0,
      };

  double passwordWindowDesignWidth(BuildContext context) =>
      min(MediaQuery.sizeOf(context).width / passwordWindowScale, 562);

  double get passwordWindowDesignHeight =>
      message == null && !loginHintVisible ? 642 : 702;

  Widget buildPasswordVaultCaption() {
    final tokens = skinTokens;
    final preparing = _pendingVaultDocuments > 0;
    return Row(
      key: const Key('passwordVaultCaption'),
      children: [
        Flexible(
          child: FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerLeft,
            child: Text.rich(
              TextSpan(
                children: [
                  TextSpan(
                    text: selectedVaultTitle,
                    style: TextStyle(
                      fontWeight:
                          tokens.isRetro ? FontWeight.bold : FontWeight.w600,
                    ),
                  ),
                  if (selectedVaultModifiedText case final modified?)
                    TextSpan(text: ', $modified'),
                ],
              ),
              key: const Key('passwordPrompt'),
              maxLines: 1,
              style: TextStyle(
                fontSize: 16,
                color:
                    tokens.isRetro ? const Color(0xff16212a) : tokens.onSurface,
                fontWeight: FontWeight.normal,
              ),
            ),
          ),
        ),
        if (spbWalletPath != null || recentVaults.isNotEmpty || preparing)
          Padding(
            padding: const EdgeInsets.only(left: 7),
            child: VaultSyncIndicator(
              key: ValueKey(
                  (_vaultSourceSelection, spbWalletPath, spbWalletUri)),
              path: spbWalletPath,
              uri: spbWalletUri,
              preparing: preparing,
              channel: spbWalletChannel,
            ),
          ),
      ],
    );
  }

  Widget buildLocked() {
    final t = skinTokens;
    final retro = t.isRetro;
    const redTop = Color(0xffd32b31);
    const redBottom = Color(0xff7f0609);
    const modeTop = Color(0xffb96b25);
    const greenTop = Color(0xff43a047);
    const greenBottom = Color(0xff1b5e20);
    const modeBottom = Color(0xff6d3107);

    final keyboard = buildPasswordKeyboard(
      redTop: redTop,
      redBottom: redBottom,
    );
    return Scaffold(
      backgroundColor: retro ? appWindowBackgroundColor : t.bg,
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            // Desktop draws the 562 × 642 design at 75 %; everything inside
            // (keys, labels, icons) scales together.
            child: SizedBox(
              key: const Key('passwordWindow'),
              width: passwordWindowDesignWidth(context) * passwordWindowScale,
              height: passwordWindowDesignHeight * passwordWindowScale,
              child: FittedBox(
                fit: BoxFit.fill,
                child: SizedBox(
                  width: passwordWindowDesignWidth(context),
                  height: passwordWindowDesignHeight,
                  child: LayoutBuilder(
                    builder: (context, constraints) => SingleChildScrollView(
                      padding: EdgeInsets.zero,
                      child: ConstrainedBox(
                        constraints: BoxConstraints(
                          minHeight: constraints.maxHeight,
                        ),
                        child: Container(
                          width: constraints.maxWidth,
                          decoration: BoxDecoration(
                            color: retro ? appWindowBackgroundColor : t.bg,
                            border: Border.all(
                              color:
                                  retro ? const Color(0xffc6c6c6) : t.outline,
                            ),
                          ),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              GestureDetector(
                                behavior: HitTestBehavior.opaque,
                                onPanStart: (_) {
                                  unawaited(startLoginWindowDrag());
                                },
                                child: Container(
                                  height: 44,
                                  color: retro
                                      ? const Color(0xff777777)
                                      : t.titleBar,
                                  alignment: Alignment.centerLeft,
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 12,
                                  ),
                                  child: Row(
                                    children: [
                                      Expanded(
                                        child: Text(
                                          'Пароль',
                                          style: retro
                                              ? const TextStyle(
                                                  color: Colors.white,
                                                  fontSize: 18,
                                                )
                                              : TextStyle(
                                                  color: t.onSurface,
                                                  fontSize: 18,
                                                  fontWeight: FontWeight.w600,
                                                ),
                                        ),
                                      ),
                                      const PasswordVersionLabel(
                                        key: Key('passwordVersion'),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                              Padding(
                                padding:
                                    const EdgeInsets.fromLTRB(20, 18, 20, 16),
                                child: Column(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  children: [
                                    buildPasswordVaultCaption(),
                                    const SizedBox(height: 8),
                                    SizedBox(
                                      height: 48,
                                      child: Row(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.stretch,
                                        children: [
                                          Expanded(
                                            child: TextSelectionTheme(
                                              data: TextSelectionThemeData(
                                                cursorColor: retro
                                                    ? Colors.black
                                                    : t.primary,
                                                selectionColor:
                                                    Colors.transparent,
                                                selectionHandleColor:
                                                    Colors.transparent,
                                              ),
                                              child: TextField(
                                                key: const Key('passwordInput'),
                                                controller: passwordController,
                                                focusNode: passwordFocusNode,
                                                autofocus: true,
                                                obscureText: !showPassword,
                                                enableSuggestions: false,
                                                autocorrect: false,
                                                // Use the app keypad or a physical keyboard.
                                                keyboardType:
                                                    TextInputType.none,
                                                textInputAction:
                                                    TextInputAction.done,
                                                onSubmitted: (_) => unlock(),
                                                decoration: InputDecoration(
                                                  isDense: true,
                                                  filled: true,
                                                  fillColor: retro
                                                      ? Colors.white
                                                      : t.surface,
                                                  border: retro
                                                      ? const OutlineInputBorder(
                                                          borderRadius:
                                                              BorderRadius.zero,
                                                        )
                                                      : modernFieldBorder(
                                                          focused: false),
                                                  enabledBorder: retro
                                                      ? null
                                                      : modernFieldBorder(
                                                          focused: false),
                                                  focusedBorder: retro
                                                      ? null
                                                      : modernFieldBorder(
                                                          focused: true),
                                                  suffixIcon: IconButton(
                                                    key: const Key(
                                                      'loginPasswordVisibility',
                                                    ),
                                                    tooltip: showPassword
                                                        ? 'Скрыть пароль'
                                                        : 'Показать пароль',
                                                    icon: Icon(
                                                      showPassword
                                                          ? Icons.visibility_off
                                                          : Icons.visibility,
                                                    ),
                                                    onPressed: () => setState(
                                                      () => showPassword =
                                                          !showPassword,
                                                    ),
                                                  ),
                                                ),
                                              ),
                                            ),
                                          ),
                                          const SizedBox(width: 6),
                                          Listener(
                                            key: const Key(
                                              'loginPasswordHintButton',
                                            ),
                                            onPointerDown: (_) =>
                                                showLoginPasswordHint(),
                                            onPointerUp: (_) =>
                                                hideLoginPasswordHint(),
                                            onPointerCancel: (_) =>
                                                hideLoginPasswordHint(),
                                            child: SizedBox.square(
                                              dimension: 48,
                                              child: passwordKey(
                                                label: 'Подсказка пароля',
                                                tooltip: 'Подсказка пароля',
                                                height: 48,
                                                top: const Color(0xffffdc58),
                                                bottom: const Color(0xffc58a00),
                                                role: SkinKeyRole.hint,
                                                onPressed: passwordFocusNode
                                                    .requestFocus,
                                                child: Icon(
                                                  Icons.question_mark,
                                                  color: retro
                                                      ? Colors.white
                                                      : t.warning,
                                                  size: retro ? 28 : 26,
                                                ),
                                              ),
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                    if (loginHintVisible) ...[
                                      const SizedBox(height: 8),
                                      Container(
                                        key: const Key('loginPasswordHint'),
                                        padding: const EdgeInsets.all(10),
                                        decoration: retro
                                            ? BoxDecoration(
                                                color: const Color(0xfffff4bc),
                                                border: Border.all(
                                                  color:
                                                      const Color(0xffb18b00),
                                                ),
                                              )
                                            : BoxDecoration(
                                                color: t.warningContainer,
                                                borderRadius:
                                                    BorderRadius.circular(10),
                                              ),
                                        child: Text(
                                          loginPasswordHint,
                                          style: retro
                                              ? null
                                              : TextStyle(
                                                  color: t.onWarningContainer,
                                                ),
                                        ),
                                      ),
                                    ],
                                    SizedBox(height: retro ? 20 : 12),
                                    if (retro)
                                      keyboard
                                    else
                                      Container(
                                        padding: const EdgeInsets.all(8),
                                        decoration: BoxDecoration(
                                          color: t.keyboardBase,
                                          borderRadius:
                                              BorderRadius.circular(16),
                                        ),
                                        child: keyboard,
                                      ),
                                    const SizedBox(height: 6),
                                    keypadRow([
                                      passwordKey(
                                        key: const Key('keypadModeUppercase'),
                                        role: SkinKeyRole.mode,
                                        label: 'ABC',
                                        tooltip: 'Заглавные',
                                        selected: virtualKeyboardMode ==
                                            VirtualKeyboardMode.uppercase,
                                        fontSize: 23,
                                        top: modeTop,
                                        bottom: modeBottom,
                                        onPressed: () =>
                                            selectVirtualKeyboardMode(
                                          VirtualKeyboardMode.uppercase,
                                        ),
                                      ),
                                      passwordKey(
                                        key: const Key('keypadModeLowercase'),
                                        role: SkinKeyRole.mode,
                                        label: 'abc',
                                        tooltip: 'Строчные',
                                        selected: virtualKeyboardMode ==
                                            VirtualKeyboardMode.lowercase,
                                        fontSize: 23,
                                        top: modeTop,
                                        bottom: modeBottom,
                                        onPressed: () =>
                                            selectVirtualKeyboardMode(
                                          VirtualKeyboardMode.lowercase,
                                        ),
                                      ),
                                      passwordKey(
                                        key: const Key('keypadModeNumeric'),
                                        role: SkinKeyRole.mode,
                                        label: '123',
                                        tooltip: 'Цифры',
                                        selected: virtualKeyboardMode ==
                                            VirtualKeyboardMode.numeric,
                                        fontSize: 23,
                                        top: modeTop,
                                        bottom: modeBottom,
                                        onPressed: () =>
                                            selectVirtualKeyboardMode(
                                          VirtualKeyboardMode.numeric,
                                        ),
                                      ),
                                      passwordKey(
                                        key: const Key('keypadModeSymbols'),
                                        role: SkinKeyRole.mode,
                                        label: '#!?',
                                        tooltip: 'Символы',
                                        selected: virtualKeyboardMode ==
                                            VirtualKeyboardMode.symbols,
                                        fontSize: 23,
                                        top: modeTop,
                                        bottom: modeBottom,
                                        onPressed: () =>
                                            selectVirtualKeyboardMode(
                                          VirtualKeyboardMode.symbols,
                                        ),
                                      ),
                                    ]),
                                    Padding(
                                      padding: EdgeInsets.symmetric(
                                          vertical: retro ? 18 : 12),
                                      child: Divider(
                                        height: 1,
                                        color: retro ? null : t.outline,
                                      ),
                                    ),
                                    Row(
                                      children: [
                                        Expanded(
                                          child: SizedBox(
                                            width: double.infinity,
                                            height: 48,
                                            child: passwordKey(
                                              key: const Key('fileMenu'),
                                              label: 'Открыть файл',
                                              tooltip: 'Открыть другую базу…',
                                              role: SkinKeyRole.outlined,
                                              child: Icon(
                                                Icons.folder_outlined,
                                                color:
                                                    retro ? Colors.white : null,
                                                size: 25,
                                              ),
                                              height: 48,
                                              fontSize: 18,
                                              top: const Color(0xffffdc58),
                                              bottom: const Color(0xffc58a00),
                                              onPressed: pickSpbWalletFile,
                                            ),
                                          ),
                                        ),
                                        const SizedBox(width: 8),
                                        Expanded(
                                          child: passwordKey(
                                            key: const Key('createVault'),
                                            role: SkinKeyRole.outlined,
                                            label: '+',
                                            tooltip: 'Создать новую базу',
                                            height: 40,
                                            fontSize: 24,
                                            fontWeight: FontWeight.bold,
                                            top: const Color(0xffffdc58),
                                            bottom: const Color(0xffc58a00),
                                            onPressed: createNewVaultFromLogin,
                                          ),
                                        ),
                                        const SizedBox(width: 8),
                                        Expanded(
                                          child: passwordKey(
                                            key: const Key('loginOk'),
                                            role: SkinKeyRole.primary,
                                            label: 'OK',
                                            height: 40,
                                            fontSize: 18,
                                            top: greenTop,
                                            bottom: greenBottom,
                                            onPressed: unlock,
                                          ),
                                        ),
                                        const SizedBox(width: 8),
                                        Expanded(
                                          child: passwordKey(
                                            key: const Key('loginCancel'),
                                            label: '',
                                            role: SkinKeyRole.danger,
                                            child: Icon(
                                              Icons.power_settings_new,
                                              color:
                                                  retro ? Colors.white : null,
                                              size: 25,
                                            ),
                                            height: 40,
                                            fontSize: 18,
                                            top: redTop,
                                            bottom: redBottom,
                                            onPressed: () {
                                              exitApplication();
                                            },
                                          ),
                                        ),
                                      ],
                                    ),
                                    if (message != null) ...[
                                      const SizedBox(height: 12),
                                      Text(
                                        message!,
                                        key: const Key('loginMessage'),
                                        style: TextStyle(
                                          color: Theme.of(
                                            context,
                                          ).colorScheme.error,
                                        ),
                                      ),
                                    ],
                                    buildSkinSelector(),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  List<SecretItem> filteredItems() {
    final query = searchController.text.trim();
    final filtered = items.where((item) {
      final template = templateFor(item.templateId);
      final text =
          '${item.title} ${item.category} ${template.name} ${item.values.values.join(' ')}'
              .toLowerCase();
      return (templateFilter.isEmpty || item.templateId == templateFilter) &&
          (query.isEmpty ||
              (spbExactSearch
                  ? spbExactSearchMatches(
                      [
                        item.title,
                        item.category,
                        template.name,
                        template.displayName,
                        ...item.values.values
                      ],
                      query,
                    )
                  : text.contains(query.toLowerCase())));
    }).toList();
    if (sortMode == 'title_asc') {
      filtered.sort((a, b) => a.title.compareTo(b.title));
    } else if (sortMode == 'template_asc') {
      filtered.sort(
        (a, b) => templateFor(
          a.templateId,
        ).name.compareTo(templateFor(b.templateId).name),
      );
    } else {
      filtered.sort((a, b) {
        final byDate = b.modifiedAt.compareTo(a.modifiedAt);
        if (byDate != 0) return byDate;
        final byTitle = a.title.toLowerCase().compareTo(b.title.toLowerCase());
        return byTitle == 0 ? a.id.compareTo(b.id) : byTitle;
      });
    }
    return filtered;
  }

  CategoryTreeNode buildCategoryTree(
    List<SecretItem> source, {
    bool includeAllCategories = true,
    Iterable<String> additionalPaths = const [],
  }) {
    final root = CategoryTreeNode('Моя база');
    final paths = <String>{...additionalPaths};
    if (includeAllCategories) {
      paths.addAll(categoryPaths);
      paths.addAll(categoryIconsByPath.keys);
      paths.addAll(categoryColorsByPath.keys);
    }
    for (final path in paths) {
      ensureCategoryTreeNode(root, path);
    }
    for (final item in source) {
      final node = ensureCategoryTreeNode(root, item.category);
      node.cards.add(item);
    }
    return root;
  }

  CategoryTreeNode ensureCategoryTreeNode(CategoryTreeNode root, String path) {
    var node = root;
    final pathParts = <String>[];
    for (final part in categoryParts(path)) {
      pathParts.add(part);
      final currentPath = pathParts.join(' / ');
      node = node.children.putIfAbsent(
        part,
        () => CategoryTreeNode(
          part,
          path: currentPath,
          iconId: categoryIconsByPath[currentPath],
          colorId: categoryColorsByPath[currentPath],
          id: categoryIdsByPath[currentPath],
        ),
      );
    }
    return node;
  }

  List<String> categoryParts(String value) {
    return value
        .split(RegExp(r'\s*/\s*'))
        .map((part) => part.trim())
        .where((part) => part.isNotEmpty && part != 'Без категории')
        .toList();
  }

  List<String> existingCategories() {
    final categories = {
      ...categoryPaths,
      ...categoryIconsByPath.keys,
      ...categoryColorsByPath.keys,
      for (final item in items)
        if (item.category.trim().isNotEmpty) item.category.trim(),
    }.toList();
    categories.sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
    return categories;
  }

  Widget categoryFolderIcon(String iconId, String? colorId) {
    return SizedBox(
      width: 38,
      height: 38,
      child: Center(
        child: templateIconWidget(
          iconId.isEmpty ? 'folder' : iconId,
          size: 30,
          color: categoryPictogramColor(colorId),
        ),
      ),
    );
  }

  Future<void> openCategoryEditorDialog({
    required CategoryTreeNode? folder,
    String parentPath = '',
  }) async {
    final wallet = spbWallet;
    if (wallet == null) {
      setState(
        () => message = 'Откройте или создайте базу перед изменением папок.',
      );
      return;
    }
    if (!ensureSpbWalletWritable()) return;
    final editing = folder != null;
    await showVaultEditor<_CategoryEditorDraft, _CategoryEditorDialogState>(
      builder: (context, key) => CategoryEditorDialog(
        key: key,
        editing: editing,
        initialName: folder?.name ?? '',
        initialIconId: folder?.iconId ?? defaultIconForCategoryPath(parentPath),
        initialColorId: folder?.colorId ?? 'template_white',
      ),
      draft: (editor) => editor.buildDraft(),
      persist: (saved) => saveCategoryEditor(wallet, folder, parentPath, saved),
    );
  }

  Future<bool> saveCategoryEditor(
    SpbWalletDatabase wallet,
    CategoryTreeNode? folder,
    String parentPath,
    _CategoryEditorDraft saved,
  ) async {
    if (!ensureSpbWalletWritable()) return false;
    final editing = folder != null;
    if (editing && saved.name == '__delete__') {
      await Future<void>.delayed(Duration.zero);
      if (!mounted) return false;
      final confirmed = await confirmDeleteCategory(folder);
      if (confirmed != true || !mounted) return false;
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted) return false;
      SessionUndoEntry? undoEntry;
      try {
        undoEntry = await captureSessionUndo(
          'Удаление папки: ${folder.name}',
          folder.iconId ?? defaultIconForCategoryPath(folder.path),
        );
        sessionTrashFolderPaths.add(folder.path);
        sessionTrash.add(
          SessionTrashEntry(
            kind: SessionTrashKind.folder,
            id: folder.path,
            title: folder.name,
            iconId: folder.iconId ?? defaultIconForCategoryPath(folder.path),
          ),
        );
        final snapshot = wallet.loadSnapshot();
        setState(() {
          applySpbSnapshot(snapshot);
          if (selectedItemId != null &&
              !items.any((entry) => entry.id == selectedItemId)) {
            selectedItemId = null;
          }
          message = null;
        });
        commitSessionUndo(undoEntry);
      } catch (error) {
        discardSessionUndo(undoEntry);
        setState(() => message = 'Не удалось удалить папку: $error');
        return false;
      }
      return true;
    }
    final fullPath = [
      if (!editing && parentPath.trim().isNotEmpty) parentPath.trim(),
      saved.name,
    ].join(' / ');
    if (editing &&
        saved.name == folder.name &&
        saved.iconId ==
            (folder.iconId ?? defaultIconForCategoryPath(folder.path)) &&
        saved.colorId == folder.colorId) {
      return true;
    }
    SessionUndoEntry? undoEntry;
    try {
      undoEntry = await captureSessionUndo(
        editing
            ? 'Изменение папки: ${folder.name}'
            : 'Создание папки: ${saved.name}',
        saved.iconId,
      );
      final spbIconId = spbIconIdForUi(saved.iconId, 'folder') ??
          syntheticSpbIconIdForUi(saved.iconId);
      final iconBytes = spbEmbeddedIconPngs[saved.iconId.toUpperCase()];
      if (editing) {
        wallet.renameCategory(
          folder.path,
          saved.name,
          spbIconId,
          iconBytes: iconBytes,
          colorId: saved.colorId,
        );
      } else {
        wallet.createCategory(
          fullPath,
          spbIconId,
          iconBytes: iconBytes,
          colorId: saved.colorId,
        );
      }
      markVaultDirty();
      final written = await writeBackSpbWallet();
      final snapshot = wallet.loadSnapshot();
      setState(() {
        applySpbSnapshot(snapshot);
        if (!editing) {
          selectedCategoryPath = fullPath;
          selectedCategoryId = categoryIdsByPath[fullPath];
          mobilePane = 1;
        }
        if (written) message = null;
      });
      commitSessionUndo(undoEntry);
      return true;
    } catch (error) {
      discardSessionUndo(undoEntry);
      setState(() => message = 'Не удалось сохранить папку: $error');
      return false;
    }
  }

  Future<bool?> confirmDeleteCategory(CategoryTreeNode folder) {
    return showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        shape: skinAlertShape(context, 4),
        title: const Text('Удалить папку'),
        content: Text(
          'Папка "${folder.name}", ее подпапки и все карточки внутри будут удалены.',
        ),
        actionsPadding: const EdgeInsets.fromLTRB(24, 8, 24, 20),
        actions: [
          SpbGradientActionButton(
            key: const Key('confirmDeleteFolderButton'),
            icon: Icons.check,
            tooltip: 'Удалить папку',
            colors: const [Color(0xff43a047), Color(0xff1b5e20)],
            onTap: () => Navigator.pop(dialogContext, true),
          ),
          const SizedBox(width: 8),
          SpbGradientActionButton(
            key: const Key('cancelDeleteFolderButton'),
            icon: Icons.close,
            tooltip: 'Отмена',
            colors: const [Color(0xffd32b31), Color(0xff7f0609)],
            onTap: () => Navigator.pop(dialogContext, false),
          ),
        ],
      ),
    );
  }

  Future<void> deleteCategoryWithConfirmation(CategoryTreeNode folder) async {
    final wallet = spbWallet;
    if (wallet == null) return;
    if (!ensureSpbWalletWritable()) return;
    final confirmed = await confirmDeleteCategory(folder);
    if (confirmed != true || !mounted) return;
    final parentParts = categoryParts(folder.path);
    if (parentParts.isNotEmpty) parentParts.removeLast();
    final parentPath = parentParts.join(' / ');
    SessionUndoEntry? undoEntry;
    try {
      undoEntry = await captureSessionUndo(
        'Удаление папки: ${folder.name}',
        folder.iconId ?? defaultIconForCategoryPath(folder.path),
      );
      sessionTrashFolderPaths.add(folder.path);
      sessionTrash.add(
        SessionTrashEntry(
          kind: SessionTrashKind.folder,
          id: folder.path,
          title: folder.name,
          iconId: folder.iconId ?? defaultIconForCategoryPath(folder.path),
        ),
      );
      final snapshot = wallet.loadSnapshot();
      setState(() {
        applySpbSnapshot(snapshot);
        if (selectedCategoryPath == folder.path ||
            selectedCategoryPath.startsWith('${folder.path} / ')) {
          selectedCategoryPath = parentPath;
          selectedCategoryId = categoryIdsByPath[parentPath];
        }
        if (selectedItemId != null &&
            !items.any((entry) => entry.id == selectedItemId)) {
          selectedItemId = null;
        }
        message = null;
      });
      commitSessionUndo(undoEntry);
    } catch (error) {
      discardSessionUndo(undoEntry);
      setState(() => message = 'Не удалось удалить папку: $error');
    }
  }

  Future<void> selectItem(SecretItem item) async {
    final current = itemById(item.id) ?? item;
    final background = current.backgroundImageBase64 ??
        spbWallet?.loadCardBackgroundBase64(current.id);
    final selected = SecretItem(
      id: current.id,
      templateId: current.templateId,
      title: current.title,
      category: current.category,
      colorId: current.colorId,
      values: current.values,
      modifiedAt: current.modifiedAt,
      attachments: current.attachments,
      hitCount: current.hitCount + 1,
      iconId: current.iconId,
      backgroundImageBase64: background,
      spbColor: current.spbColor,
      fieldOrder: current.fieldOrder,
      hiddenFieldIds: current.hiddenFieldIds,
      customFields: current.customFields,
    );
    setState(() {
      selectedItemId = selected.id;
      recentlyOpenedItemIds
        ..remove(selected.id)
        ..insert(0, selected.id);
      if (recentlyOpenedItemIds.length > 10) {
        recentlyOpenedItemIds.removeRange(10, recentlyOpenedItemIds.length);
      }
      items = [
        for (final entry in items)
          if (entry.id == selected.id) selected else entry,
      ];
      itemsById[selected.id] = selected;
    });
    if (spbWallet == null) {
      setState(
        () => message = 'Откройте или создайте базу перед изменением карточек.',
      );
    }
  }

  Future<void> openCardPreviewDialog(
    SecretItem item, {
    bool preserveSearch = false,
  }) async {
    await selectItem(item);
    if (!mounted) return;
    var previewItem = itemById(item.id) ?? item;
    while (true) {
      if (!mounted) return;
      final action = await showDialog<CardPreviewAction>(
        context: context,
        builder: (context) => skinCardFieldsTheme(
          context,
          CardPreviewDialog(
            item: previewItem,
            template: templateFor(previewItem.templateId),
            loadAttachmentBytes: spbWallet == null
                ? null
                : (attachmentId) async =>
                    spbWallet!.readAttachmentBytes(attachmentId),
            onAddAttachment:
                spbWallet == null ? null : addAttachmentFromPreview,
          ),
        ),
      );
      if (!mounted || !unlocked) return;
      final latestItem = itemById(previewItem.id) ?? previewItem;
      if (action == CardPreviewAction.edit) {
        await openItemDialog(item: latestItem);
        if (!mounted || !unlocked) return;
        previewItem = itemById(latestItem.id) ?? latestItem;
        continue;
      }
      if (action == CardPreviewAction.delete) {
        await deleteItemWithConfirmation(latestItem);
      }
      previewItem = itemById(latestItem.id) ?? latestItem;
      break;
    }
    if (!mounted || !unlocked) return;
    if (!preserveSearch) revealCardFolder(previewItem);
  }

  Future<void> openFrequentCard(SecretItem item) async {
    await openCardPreviewDialog(item);
  }

  void revealCardFolder(SecretItem item) {
    final latestItem = itemById(item.id);
    final categoryPath = latestItem?.category ?? item.category;
    final parts = categoryParts(categoryPath);
    final parentPaths = <String>{};
    for (var index = 1; index <= parts.length; index++) {
      parentPaths.add(parts.take(index).join(' / '));
    }

    searchController.clear();
    setState(() {
      mobileTemplatesOpen = false;
      iconLibraryOpen = false;
      mobilePane = 1;
      spbSubmittedSearchQuery = '';
      selectedCategoryPath = categoryPath;
      selectedCategoryId = categoryIdsByPath[categoryPath];
      expandedCategoryPaths.addAll(parentPaths);
      selectedItemId = latestItem?.id;
    });
  }

  Future<SecretItem?> addAttachmentFromPreview(SecretItem item) async {
    final picked = await FilePicker.platform.pickFiles(withData: true);
    final file = picked?.files.single;
    if (file == null) return null;
    final bytes = file.bytes ??
        (file.path == null ? null : await File(file.path!).readAsBytes());
    if (bytes == null) return null;
    final updated = SecretItem(
      id: item.id,
      templateId: item.templateId,
      title: item.title,
      category: item.category,
      colorId: item.colorId,
      values: item.values,
      attachments: [
        ...item.attachments,
        SecretAttachment(
          id: '',
          fileName: file.name,
          size: bytes.length,
          pendingBytes: bytes,
        ),
      ],
      modifiedAt: DateTime.now().toUtc(),
      hitCount: item.hitCount,
      iconId: item.iconId,
      backgroundImageBase64: item.backgroundImageBase64,
      spbColor: item.spbColor,
      fieldOrder: item.fieldOrder,
      hiddenFieldIds: item.hiddenFieldIds,
      customFields: item.customFields,
    );
    final savedId = await persistItem(updated);
    return savedId == null ? null : itemById(savedId);
  }

  Future<void> deleteSpbCardsWithConfirmation(
    List<SecretItem> selectedCards,
  ) async {
    if (!ensureSpbWalletWritable() || selectedCards.isEmpty) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        shape: skinAlertShape(context, 0),
        title: const Text('Удалить карточки'),
        content: Text(
          'Выбранные карточки (${selectedCards.length}) будут удалены из базы.',
        ),
        actions: [
          TextButton(
            key: const Key('confirmDeleteSelectedCardsButton'),
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('Удалить'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Отмена'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    final wallet = spbWallet;
    if (wallet == null) return;
    final ids = selectedCards.map((item) => item.id).toSet();
    SessionUndoEntry? undoEntry;
    try {
      undoEntry = await captureSessionUndo(
        'Удаление карточек: ${selectedCards.length}',
        itemIconId(
          selectedCards.first,
          templateFor(selectedCards.first.templateId),
        ),
      );
      for (final item in selectedCards) {
        sessionTrashCardIds.add(item.id);
        sessionTrash.add(
          SessionTrashEntry(
            kind: SessionTrashKind.card,
            id: item.id,
            title: item.title,
            iconId: itemIconId(item, templateFor(item.templateId)),
          ),
        );
      }
      setState(() {
        items = items.where((item) => !ids.contains(item.id)).toList();
        itemsById.removeWhere((id, _) => ids.contains(id));
        recentlyOpenedItemIds.removeWhere(ids.contains);
        selectedItemIds.clear();
        selectedItemId = null;
        message = null;
      });
      commitSessionUndo(undoEntry);
    } catch (error) {
      discardSessionUndo(undoEntry);
      showSpbOperationMessage('Не удалось удалить карточки: $error');
    }
  }

  Future<bool> deleteItemWithConfirmation(SecretItem item) async {
    if (!ensureSpbWalletWritable()) return false;
    final itemTemplate = templateFor(item.templateId);
    final isNote = itemTemplate.id == 'tpl_note' ||
        itemTemplate.name.toLowerCase().contains('замет');
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        shape: skinAlertShape(context, 0),
        title: Text(isNote ? 'Удалить заметку' : 'Удалить карточку'),
        content: Text('Карточка "${item.title}" будет удалена из базы.'),
        actionsPadding: const EdgeInsets.fromLTRB(24, 8, 24, 20),
        actions: [
          SpbGradientActionButton(
            key: const Key('confirmDeleteCardButton'),
            icon: Icons.check,
            tooltip: isNote ? 'Удалить заметку' : 'Удалить карточку',
            colors: const [Color(0xff43a047), Color(0xff1b5e20)],
            onTap: () => Navigator.pop(dialogContext, true),
          ),
          const SizedBox(width: 8),
          SpbGradientActionButton(
            key: const Key('cancelDeleteCardButton'),
            icon: Icons.close,
            tooltip: 'Отмена',
            colors: const [Color(0xffd32b31), Color(0xff7f0609)],
            onTap: () => Navigator.pop(dialogContext, false),
          ),
        ],
      ),
    );
    if (confirmed != true) return false;
    final wallet = spbWallet;
    if (wallet == null) {
      setState(
        () => message = 'Откройте или создайте базу перед удалением карточек.',
      );
      return false;
    }
    SessionUndoEntry? undoEntry;
    try {
      undoEntry = await captureSessionUndo(
        'Удаление карточки: ${item.title}',
        itemIconId(item, templateFor(item.templateId)),
      );
      sessionTrashCardIds.add(item.id);
      sessionTrash.add(
        SessionTrashEntry(
          kind: SessionTrashKind.card,
          id: item.id,
          title: item.title,
          iconId: itemIconId(item, templateFor(item.templateId)),
        ),
      );
      setState(() {
        items = items.where((entry) => entry.id != item.id).toList();
        itemsById.remove(item.id);
        if (selectedItemId == item.id) selectedItemId = null;
        recentlyOpenedItemIds.remove(item.id);
        message = null;
      });
      commitSessionUndo(undoEntry);
      return true;
    } catch (error) {
      discardSessionUndo(undoEntry);
      setState(() => message = 'Не удалось удалить карточку: $error');
      return false;
    }
  }

  CardTemplate templateFor(String id) {
    final indexed = templatesById[id];
    if (indexed != null) return indexed;
    return templates.isEmpty ? builtInTemplates().first : templates.first;
  }

  SecretItem? itemById(String id) => itemsById[id];

  Future<SecretItem?> openItemDialog({
    SecretItem? item,
    String? initialCategory,
  }) async {
    if (templates.isEmpty) {
      if (mounted) {
        setState(
          () => message =
              'В базе нет шаблонов. Сначала создайте или импортируйте шаблон.',
        );
      }
      return null;
    }
    SecretItem? persisted;
    final savedManually =
        await showVaultEditor<SecretItem, _ItemEditorDialogState>(
      barrierDismissible: false,
      builder: (context, key) => skinCardFieldsTheme(
        context,
        ItemEditorDialog(
          key: key,
          templates: templates,
          categories: existingCategories(),
          categoryIcons: {
            for (final category in existingCategories())
              category: categoryIconsByPath[category] ??
                  defaultIconForCategoryPath(category),
          },
          initial: item,
          initialTemplateId: item == null
              ? preferredNewCardTemplateId(
                  templates,
                  lastCreatedCardTemplateId,
                )
              : null,
          initialCategory: initialCategory,
          supportsAttachments: spbWallet != null,
          loadAttachmentBytes: spbWallet == null
              ? null
              : (attachmentId) async =>
                  spbWallet!.readAttachmentBytes(attachmentId),
        ),
      ),
      draft: (editor) => editor.buildDraft(),
      persist: (saved) async {
        final savedId = await persistItem(saved);
        if (savedId == null) return false;
        persisted = itemById(savedId) ?? saved;
        return true;
      },
    );
    if (!mounted || !unlocked || closingForInactivity) return persisted;
    if (item != null && persisted == null) {
      setState(() => selectedItemId = item.id);
    }
    var card = persisted;
    if (card == null) return null;
    if (savedManually && card.customFields.isNotEmpty) {
      card = await offerTemplateForCard(card);
    }
    if (item == null && templatesById.containsKey(card.templateId)) {
      lastCreatedCardTemplateId = card.templateId;
    }
    return card;
  }

  Future<SecretItem> offerTemplateForCard(SecretItem card) async {
    final source = templateFor(card.templateId);
    final fields = fieldsForItem(source, card, includeHidden: true);
    var savedCard = card;
    await showVaultEditor<CardTemplate, _TemplateEditorDialogState>(
      builder: (context, key) => skinCardFieldsTheme(
        context,
        TemplateEditorDialog(
          key: key,
          fromCard: true,
          cardSourceTemplate: source,
          templateFolders: spbTemplateFolderNames,
          initial: CardTemplate(
            id: makeId('tpl'),
            name: card.title,
            iconId: itemIconId(card, source),
            colorId: card.colorId,
            spbColor: card.spbColor,
            categoryPath: source.displayCategoryPath,
            fields: fields,
          ),
        ),
      ),
      draft: (editor) => editor.buildDraft(),
      persist: (proposal) async {
        final updated = await saveTemplateForCard(card, source, proposal);
        if (updated == null) return false;
        savedCard = updated;
        return true;
      },
    );
    return savedCard;
  }

  Future<SecretItem?> saveTemplateForCard(
    SecretItem card,
    CardTemplate source,
    CardTemplate proposal,
  ) async {
    final updateExisting = proposal.id == source.id;
    if (!await saveSpbTemplateDefinition(proposal, isNew: !updateExisting)) {
      return null;
    }
    if (!mounted || !unlocked) return null;
    final created = templatesById[selectedTemplateId];
    if (created == null) return null;
    final sourceFields = proposal.fields
        .where((field) => field.id != spbDescriptionFieldId)
        .toList();
    final mapping = <String, String>{
      for (var i = 0; i < sourceFields.length; i++)
        sourceFields[i].id: created.fields[i].id,
    };
    final converted = SecretItem(
      id: card.id,
      templateId: created.id,
      title: card.title,
      category: card.category,
      colorId: card.colorId,
      values: {
        for (final entry in card.values.entries)
          mapping[entry.key] ?? entry.key: entry.value,
      },
      modifiedAt: card.modifiedAt,
      attachments: card.attachments,
      hitCount: card.hitCount,
      iconId: card.iconId,
      backgroundImageBase64: card.backgroundImageBase64,
      spbColor: card.spbColor,
      fieldOrder: [for (final id in card.fieldOrder) mapping[id] ?? id],
      hiddenFieldIds: {for (final id in card.hiddenFieldIds) mapping[id] ?? id},
    );
    final savedId = await saveSpbItem(
      converted,
      useTemplateView: true,
      replacedFieldIds: mapping.keys.toSet(),
    );
    return savedId == null ? null : itemById(savedId) ?? converted;
  }

  Future<String?> persistItem(SecretItem saved) async {
    if (spbWallet != null) {
      return saveSpbItem(saved);
    }
    setState(
      () => message = 'Откройте или создайте базу перед сохранением карточек.',
    );
    return null;
  }

  bool spbItemsHaveSameStoredContent(SecretItem first, SecretItem second) {
    if (first.templateId != second.templateId ||
        first.title != second.title ||
        first.category != second.category ||
        first.colorId != second.colorId ||
        first.iconId != second.iconId ||
        first.backgroundImageBase64 != second.backgroundImageBase64 ||
        first.spbColor != second.spbColor ||
        !mapEquals(first.values, second.values) ||
        jsonEncode(
                first.customFields.map((field) => field.toJson()).toList()) !=
            jsonEncode(
                second.customFields.map((field) => field.toJson()).toList()) ||
        !listEquals(first.fieldOrder, second.fieldOrder) ||
        !setEquals(first.hiddenFieldIds, second.hiddenFieldIds) ||
        first.attachments.length != second.attachments.length) {
      return false;
    }
    for (var index = 0; index < first.attachments.length; index++) {
      final original = first.attachments[index];
      final edited = second.attachments[index];
      if (original.id != edited.id ||
          original.fileName != edited.fileName ||
          original.size != edited.size ||
          edited.deleted ||
          edited.pendingBytes != null) {
        return false;
      }
    }
    return true;
  }

  bool spbTemplatesHaveSameStoredContent(
    CardTemplate first,
    CardTemplate second,
  ) {
    if (first.name != second.name ||
        first.iconId != second.iconId ||
        first.colorId != second.colorId ||
        first.spbColor != second.spbColor ||
        first.categoryPath != second.categoryPath ||
        first.fields.length != second.fields.length) {
      return false;
    }
    for (var index = 0; index < first.fields.length; index++) {
      final original = first.fields[index];
      final edited = second.fields[index];
      if (original.id != edited.id ||
          original.label != edited.label ||
          original.type != edited.type ||
          original.required != edited.required ||
          original.secret != edited.secret) {
        return false;
      }
    }
    return true;
  }

  Future<String?> saveSpbItem(
    SecretItem saved, {
    bool useTemplateView = false,
    Set<String> replacedFieldIds = const {},
  }) async {
    final wallet = spbWallet;
    if (wallet == null) return null;
    if (!ensureSpbWalletWritable()) return null;
    final cardId = isSpbHexId(saved.id) ? saved.id : SpbWalletDatabase.makeId();
    final existing = itemById(saved.id);
    if (existing != null && spbItemsHaveSameStoredContent(existing, saved)) {
      return existing.id;
    }
    final hasAttachmentChanges = saved.attachments.any(
      (attachment) => attachment.deleted || attachment.pendingBytes != null,
    );
    final needsCategoryRefresh = saved.category.trim().isNotEmpty &&
        !categoryIdsByPath.containsKey(saved.category);
    final template = templateFor(saved.templateId);
    SessionUndoEntry? undoEntry;
    try {
      undoEntry = await captureSessionUndo(
        existing == null
            ? 'Создание карточки: ${saved.title}'
            : 'Изменение карточки: ${saved.title}',
        itemIconId(saved, template),
      );
      if (!wallet.hasTemplate(saved.templateId)) {
        wallet.saveTemplate(
          SpbWalletTemplateDraft(
            id: template.id,
            name: template.name == 'Неизвестный шаблон'
                ? 'Восстановлено: ${saved.title}'
                : template.name,
            iconId: spbIconIdForUi(template.iconId, template.iconId),
            cardColor: template.spbColor ?? paletteColorToSpb(template.colorId),
            fields: template.fields
                .where((field) => field.id != spbDescriptionFieldId)
                .map(
                  (field) => SpbWalletTemplateFieldRecord(
                    id: field.id,
                    name: field.label,
                    templateId: template.id,
                    fieldTypeId: spbFieldTypeId(field),
                  ),
                )
                .toList(),
          ),
        );
      }
      wallet.saveCard(
        SpbWalletCardDraft(
          useTemplateView: useTemplateView,
          replacedFieldIds: replacedFieldIds,
          id: cardId,
          title: saved.title,
          description: saved.values[spbDescriptionFieldId] ?? '',
          categoryPath: saved.category,
          templateId: saved.templateId,
          fieldValues: {
            for (final entry in saved.values.entries)
              if (entry.key != spbDescriptionFieldId) entry.key: entry.value,
          },
          cardColor: saved.spbColor ?? paletteColorToSpb(saved.colorId),
          iconId: spbIconIdForUi(itemIconId(saved, template), template.iconId),
          iconBytes: saved.iconId == null
              ? null
              : spbEmbeddedIconPngs[saved.iconId!.toUpperCase()],
          backgroundImageBase64: saved.backgroundImageBase64,
          fieldOrder: saved.fieldOrder,
          hiddenFieldIds: saved.hiddenFieldIds,
          customFields:
              saved.customFields.map((field) => field.toJson()).toList(),
          modifiedAt: saved.modifiedAt,
        ),
      );
      markVaultDirty();
      for (final attachment in saved.attachments) {
        if (attachment.deleted) {
          if (attachment.id.isNotEmpty) {
            wallet.deleteAttachment(attachment.id);
          }
          continue;
        }
        if (attachment.pendingBytes != null) {
          wallet.saveAttachment(
            cardId: cardId,
            attachmentId: attachment.id.isEmpty ? null : attachment.id,
            fileName: attachment.fileName,
            bytes: attachment.pendingBytes!,
          );
        }
      }
      final written = await writeBackSpbWallet();
      final persistedAttachments = hasAttachmentChanges
          ? wallet
              .loadAttachments(cardId)
              .map(
                (attachment) => SecretAttachment(
                  id: attachment.id,
                  fileName: attachment.fileName,
                  size: attachment.size,
                  decodeError: attachment.decodeError,
                ),
              )
              .toList(growable: false)
          : List<SecretAttachment>.from(saved.attachments);
      final refreshedCategories =
          needsCategoryRefresh ? wallet.loadCategories() : null;
      setState(() {
        final persisted = SecretItem(
          id: cardId,
          templateId: saved.templateId,
          title: saved.title,
          category: saved.category,
          colorId: saved.colorId,
          values: Map<String, String>.from(saved.values),
          modifiedAt: saved.modifiedAt,
          attachments: persistedAttachments,
          hitCount: existing?.hitCount ?? 0,
          iconId: saved.iconId,
          backgroundImageBase64: saved.backgroundImageBase64,
          spbColor: saved.spbColor,
          fieldOrder: List<String>.from(saved.fieldOrder),
          hiddenFieldIds: Set<String>.from(saved.hiddenFieldIds),
          customFields: saved.customFields,
        );
        if (existing == null) {
          items = [...items, persisted];
        } else {
          items = [
            for (final item in items)
              if (item.id == cardId) persisted else item,
          ];
        }
        itemsById[cardId] = persisted;
        if (refreshedCategories != null) {
          categoryIconsByPath = spbCategoryIconsToUi(refreshedCategories);
          categoryColorsByPath = spbCategoryColorsToUi(refreshedCategories);
          categoryIdsByPath = spbCategoryIdsToUi(refreshedCategories);
          categoryPathsById = {
            for (final entry in categoryIdsByPath.entries)
              entry.value: entry.key,
          };
          categoryPaths = spbCategoryPathsToUi(refreshedCategories);
        }
        selectedItemId = cardId;
        if (written) message = null;
      });
      commitSessionUndo(undoEntry);
      return cardId;
    } catch (error) {
      discardSessionUndo(undoEntry);
      setState(() => message = 'Не удалось сохранить базу: $error');
      return null;
    }
  }

  Future<void> editSelectedSpbTemplate() async {
    final template = selectedSpbTemplate();
    if (template == null) {
      showTemplateActionMessage('Выберите шаблон для редактирования.');
      return;
    }
    await openTemplateDialog(template: template);
  }

  Future<void> deleteSelectedSpbTemplate() async {
    final template = selectedSpbTemplate();
    if (template == null) {
      showTemplateActionMessage('Выберите шаблон для удаления.');
      return;
    }
    await deleteTemplateWithConfirmation(template);
  }

  Future<void> importSpbTemplate() async {
    try {
      final picked = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: const ['swt'],
        withData: true,
      );
      final file = picked?.files.single;
      if (file == null) return;
      final data = file.bytes ??
          (file.path == null ? null : await File(file.path!).readAsBytes());
      if (data == null || data.isEmpty) {
        throw const FormatException('Файл шаблона пуст.');
      }
      final imported = decodeSwtTemplate(Uint8List.fromList(data));
      final saved = await saveSpbTemplateDefinition(imported, isNew: true);
      if (saved) {
        showTemplateActionMessage(
            'Шаблон «${imported.displayName}» импортирован.');
      }
    } catch (error) {
      showTemplateActionMessage('Не удалось импортировать SWT: $error');
    }
  }

  Future<void> exportSelectedSpbTemplate() async {
    final template = selectedSpbTemplate();
    if (template == null) {
      showTemplateActionMessage('Выберите шаблон для экспорта.');
      return;
    }
    try {
      final payload = const JsonEncoder.withIndent('  ').convert({
        'format': 'WalletAPS.SWT',
        'version': 1,
        'template': template.toJson(),
      });
      final data = Uint8List.fromList(utf8.encode(payload));
      final safeName =
          template.displayName.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_').trim();
      final path = await FilePicker.platform.saveFile(
        dialogTitle: 'Экспорт шаблона',
        fileName: '${safeName.isEmpty ? 'Шаблон' : safeName}.swt',
        type: FileType.custom,
        allowedExtensions: const ['swt'],
        bytes: Platform.isAndroid || Platform.isIOS ? data : null,
      );
      if (path == null) return;
      if (!Platform.isAndroid && !Platform.isIOS) {
        final outputPath =
            path.toLowerCase().endsWith('.swt') ? path : '$path.swt';
        ensureTargetIsNotActiveVault(outputPath);
        await writeBytesAtomically(File(outputPath), data);
      }
      showTemplateActionMessage(
          'Шаблон «${template.displayName}» экспортирован.');
    } catch (error) {
      showTemplateActionMessage('Не удалось экспортировать SWT: $error');
    }
  }

  /// "Папки шаблонов для новых баз": new bases put their templates into the
  /// folders of the open base.
  Future<void> saveTemplateLayoutForNewVaults() async {
    final wallet = spbWallet;
    if (wallet == null) return;
    try {
      final layout = wallet.captureTemplateLayout();
      await saveTemplateLayoutForNewVaultsFile(layout);
      showTemplateActionMessage(
        'Новые базы получат эти папки шаблонов: шаблонов — '
        '${layout.templates.length}, папок — ${layout.folderCount}.',
      );
    } catch (error) {
      showTemplateActionMessage('Не удалось сохранить папки шаблонов: $error');
    }
  }

  void showTemplateActionMessage(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(content: Text(text), duration: const Duration(seconds: 3)),
      );
  }

  Future<void> openTemplateDialog({
    CardTemplate? template,
    CardTemplate? draft,
  }) async {
    await showVaultEditor<CardTemplate, _TemplateEditorDialogState>(
      builder: (context, key) => skinCardFieldsTheme(
        context,
        TemplateEditorDialog(
          key: key,
          initial: draft ?? template,
          initialCategoryPath: selectedTemplateFolder ?? '',
          templateFolders: spbTemplateFolderNames,
        ),
      ),
      draft: (editor) => editor.buildDraft(),
      persist: (saved) => saveSpbTemplateDefinition(
        saved,
        isNew: template == null,
      ),
    );
  }

  Future<void> openTemplatePreview(CardTemplate template) async {
    setState(() => selectedTemplateId = template.id);
    var currentTemplate = template;
    while (mounted) {
      final action = await showDialog<TemplatePreviewAction>(
        context: context,
        builder: (context) => skinCardFieldsTheme(
          context,
          TemplatePreviewDialog(template: currentTemplate),
        ),
      );
      if (!mounted || !unlocked) return;
      if (action == TemplatePreviewAction.edit) {
        await openTemplateDialog(template: currentTemplate);
      } else if (action == TemplatePreviewAction.delete) {
        if (await deleteTemplateWithConfirmation(currentTemplate)) return;
      } else {
        return;
      }
      if (!mounted || !unlocked) return;
      final updated =
          templates.where((entry) => entry.id == template.id).firstOrNull;
      if (updated == null) return;
      currentTemplate = updated;
    }
  }

  Future<bool> saveSpbTemplateDefinition(
    CardTemplate saved, {
    required bool isNew,
  }) async {
    if (spbWallet != null) {
      if (!ensureSpbWalletWritable()) return false;
      if (!isNew) {
        final existing = templatesById[saved.id];
        if (existing != null &&
            spbTemplatesHaveSameStoredContent(existing, saved)) {
          return true;
        }
      }
      final prepared = prepareSpbTemplate(saved, isNew);
      SessionUndoEntry? undoEntry;
      try {
        undoEntry = await captureSessionUndo(
          isNew
              ? 'Создание шаблона: ${saved.name}'
              : 'Изменение шаблона: ${saved.name}',
          saved.iconId,
        );
        spbWallet!.saveTemplate(spbTemplateDraftFor(prepared));
        markVaultDirty();
        final written = await writeBackSpbWallet();
        final updated = spbWallet!.loadSnapshot();
        setState(() {
          applySpbSnapshot(updated);
          selectedTemplateId = prepared.id;
          selectedTemplateFolder = spbTemplateFolderFor(prepared);
          expandedTemplateFolders.add(selectedTemplateFolder!);
          if (written) message = null;
        });
        commitSessionUndo(undoEntry);
        return true;
      } catch (error) {
        discardSessionUndo(undoEntry);
        setState(
          () => message = 'Не удалось сохранить шаблон базы: $error',
        );
        return false;
      }
    }
    setState(
      () => message = 'Откройте или создайте базу перед сохранением шаблонов.',
    );
    return false;
  }

  SpbWalletTemplateDraft spbTemplateDraftFor(CardTemplate prepared) =>
      SpbWalletTemplateDraft(
        id: prepared.id,
        name: prepared.name,
        iconId: spbIconIdForUi(prepared.iconId, prepared.iconId),
        cardColor: prepared.spbColor ?? paletteColorToSpb(prepared.colorId),
        categoryPath: prepared.categoryPath,
        iconBytes: prepared.embeddedIconBase64 == null
            ? null
            : base64Decode(prepared.embeddedIconBase64!),
        iconFileName: prepared.iconFileName,
        fields: prepared.fields
            .where((field) => field.id != spbDescriptionFieldId)
            .map(
              (field) => SpbWalletTemplateFieldRecord(
                id: field.id,
                name: field.label,
                templateId: prepared.id,
                fieldTypeId: spbFieldTypeId(field),
              ),
            )
            .toList(),
      );

  CardTemplate prepareSpbTemplate(CardTemplate template, bool isNew) {
    final id = isNew ? SpbWalletDatabase.makeId() : template.id;
    return CardTemplate(
      id: id,
      name: template.name,
      iconId: template.iconId,
      colorId: template.colorId,
      embeddedIconBase64: template.embeddedIconBase64,
      iconFileName: template.iconFileName,
      spbColor: template.spbColor,
      categoryPath: template.categoryPath,
      fields: template.fields
          .where((field) => field.id != spbDescriptionFieldId)
          .map(
            (field) => FieldDefinition(
              id: spbTemplateFieldId(field.id, isNew),
              label: field.label,
              type: field.type,
              required: field.required,
              secret: fieldTypeIsSecret(field.type),
            ),
          )
          .toList(),
    );
  }

  String spbTemplateFieldId(String fieldId, bool templateIsNew) {
    if (templateIsNew || !isSpbHexId(fieldId)) {
      return SpbWalletDatabase.makeId();
    }
    return fieldId;
  }

  bool isSpbHexId(String value) =>
      RegExp(r'^[0-9A-Fa-f]+$').hasMatch(value) && value.length.isEven;

  Future<void> runSync() async {
    if (spbWallet == null) {
      setState(() => message = 'Запись доступна после открытия базы.');
      return;
    }
    if (!vaultDirty) {
      showSpbOperationMessage('Изменений нет. Файл базы не перезаписывался.');
      return;
    }
    final ok = await writeBackSpbWallet();
    if (!mounted) return;
    showSpbOperationMessage(
      ok
          ? 'База успешно сохранена.'
          : 'Исходный файл не записан. Можно повторить сохранение.',
    );
    if (ok) {
      setState(() => message = 'База сохранена локально.');
    }
  }

  Future<void> saveVaultThroughExplorer() async {
    final sourcePath = spbWalletPath;
    if (spbWallet == null || sourcePath == null || sourcePath.isEmpty) {
      setState(() => message = 'Запись доступна после открытия базы.');
      return;
    }
    final written = await writeBackSpbWallet();
    if (!written || !mounted) return;
    final source = File(sourcePath);
    final suggestedName = spbWalletDisplayPath == null ||
            spbWalletDisplayPath!.startsWith('content://')
        ? '${selectedVaultTitle.replaceFirst(RegExp(r'\.swl$', caseSensitive: false), '')}.swl'
        : File(spbWalletDisplayPath!).uri.pathSegments.last;
    try {
      if (usesDocumentProviderVaults) {
        final document = await spbWalletChannel
            .invokeMapMethod<String, Object?>('createSpbWalletDocument', {
          'displayName': suggestedName,
        });
        final uri = document?['uri']?.toString();
        if (uri == null || uri.isEmpty) return;
        final snapshot = await createTemporaryWalletSnapshot(
          spbWallet!,
          'save-as',
        );
        try {
          final copied = await spbWalletChannel.invokeMethod<bool>(
            'writeSpbWallet',
            {'uri': uri, 'localPath': snapshot.path},
          );
          if (copied != true) {
            throw StateError('Системный проводник не записал выбранный файл.');
          }
        } finally {
          try {
            if (snapshot.existsSync()) await snapshot.delete();
          } on FileSystemException {
            // Android eventually clears stale cache snapshots.
          }
        }
      } else {
        final targetPath = await FilePicker.platform.saveFile(
          dialogTitle: 'Сохранить базу',
          fileName: suggestedName,
          initialDirectory: source.parent.path,
          type: FileType.custom,
          allowedExtensions: const ['swl'],
        );
        if (targetPath == null || targetPath.trim().isEmpty) return;
        if (pathsReferToSameFile(targetPath, source.path)) {
          throw StateError(
            'Нельзя сохранять копию поверх открытой базы.',
          );
        }
        await backupWalletAtomically(spbWallet!, File(targetPath));
      }
      if (!mounted) return;
      setState(() => message = 'База сохранена.');
      showSpbOperationMessage('База сохранена.');
    } catch (error) {
      if (!mounted) return;
      showSpbOperationMessage('Не удалось сохранить базу: $error');
    }
  }

  Future<void> saveWorkingCopyAs(
    SpbWalletDatabase wallet,
    String previousFailure,
  ) async {
    if (_savingWorkingCopy || !unlocked || !identical(spbWallet, wallet)) {
      return;
    }
    _savingWorkingCopy = true;
    recordUserActivity();
    ScaffoldMessenger.of(context).removeCurrentSnackBar();
    final sourcePath = spbWalletPath ?? wallet.path;
    final baseName = safeFileComponent(selectedVaultTitle);
    File? snapshot;
    try {
      snapshot = await createTemporaryWalletSnapshot(wallet, 'working-copy');
      if (!mounted) return;
      final path = await FilePicker.platform.saveFile(
        dialogTitle: 'Сохранить рабочую копию как…',
        fileName: '${baseName.isEmpty ? 'База' : baseName}_рабочая_копия.swl',
        type: FileType.custom,
        allowedExtensions: const ['swl'],
        bytes: usesDocumentProviderVaults ? await snapshot.readAsBytes() : null,
      );
      if (path == null || path.trim().isEmpty) {
        if (identical(spbWallet, wallet)) {
          showWorkingCopySaveError(previousFailure);
        }
        return;
      }
      if (!usesDocumentProviderVaults) {
        final targetPath =
            path.toLowerCase().endsWith('.swl') ? path : '$path.swl';
        if (pathsReferToSameFile(targetPath, sourcePath)) {
          throw StateError('Выберите другой файл для рабочей копии.');
        }
        ensureTargetIsNotActiveVault(targetPath);
        await copyFileAtomically(snapshot, File(targetPath));
      }
      showSpbOperationMessage('Рабочая копия сохранена.');
    } catch (error) {
      showWorkingCopySaveError('Не удалось сохранить рабочую копию: $error');
    } finally {
      try {
        if (snapshot?.existsSync() == true) await snapshot!.delete();
      } on FileSystemException {
        // The temporary directory may already have been cleaned by the system.
      }
      _savingWorkingCopy = false;
      if (mounted) recordUserActivity();
    }
  }
}

class SpbFolderHighlightPainter extends CustomPainter {
  const SpbFolderHighlightPainter(this.highlightHeight, {this.modernColor});

  final double highlightHeight;

  /// Selection colour of the Light and Dark skins; Retro keeps its gradient.
  final Color? modernColor;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Rect.fromLTWH(
      0,
      (size.height - highlightHeight) / 2,
      size.width,
      highlightHeight,
    );
    final modern = modernColor;
    if (modern != null) {
      canvas.drawRRect(
        RRect.fromRectAndRadius(rect.inflate(4), const Radius.circular(8)),
        Paint()..color = modern,
      );
      return;
    }
    final paint = Paint()
      ..shader = const LinearGradient(
        colors: [Color(0xffb9dcf5), Color(0xffedf7fe)],
      ).createShader(rect);
    canvas.drawRect(rect, paint);
  }

  @override
  bool shouldRepaint(covariant SpbFolderHighlightPainter oldDelegate) =>
      oldDelegate.highlightHeight != highlightHeight ||
      oldDelegate.modernColor != modernColor;
}

class _Spb3dArrowButton extends StatelessWidget {
  const _Spb3dArrowButton({
    required this.icon,
    required this.onPressed,
    super.key,
  });

  final IconData icon;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    if (onPressed == null) {
      return const SizedBox(width: 38, height: 34);
    }
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onPressed,
        borderRadius: BorderRadius.circular(3),
        child: Ink(
          width: 38,
          height: 34,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(3),
            border: Border.all(color: skinGrayBorder(context)),
            gradient: skinGrayGradient(context, const Color(0xff8d8d8d)),
            boxShadow: skinGrayShadow(context),
          ),
          child: Icon(
            icon,
            size: 30,
            color: skinGrayForeground(context),
            shadows: const [
              Shadow(color: Colors.white70, offset: Offset(0, -1)),
              Shadow(color: Color(0x66000000), offset: Offset(0, 1)),
            ],
          ),
        ),
      ),
    );
  }
}

class PasswordStrengthBar extends StatelessWidget {
  const PasswordStrengthBar({required this.password, super.key});

  final String password;

  @override
  Widget build(BuildContext context) {
    final score = passwordStrengthScore(password);
    final t = WalletSkinTokens.of(context);
    final colors = t.isRetro
        ? const <Color>[
            Color(0xffb71c1c),
            Color(0xffd32f2f),
            Color(0xfff57c00),
            Color(0xfffbc02d),
            Color(0xff7cb342),
            Color(0xff2e7d32),
          ]
        : t.strength;
    const labels = <String>[
      'не задан',
      'очень слабый',
      'слабый',
      'средний',
      'надежный',
      'очень надежный',
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 8,
          runSpacing: 2,
          children: [
            const Text('Надежность пароля'),
            Text(labels[score]),
          ],
        ),
        const SizedBox(height: 4),
        ClipRect(
          child: LinearProgressIndicator(
            minHeight: 8,
            value: score == 0 ? 0 : score / 5,
            backgroundColor:
                t.isRetro ? const Color(0xffc8c8c8) : t.strengthEmpty,
            valueColor: AlwaysStoppedAnimation<Color>(colors[score]),
            borderRadius:
                t.isRetro ? BorderRadius.zero : BorderRadius.circular(2),
          ),
        ),
      ],
    );
  }
}

class _PasswordKeypadDialog extends StatefulWidget {
  const _PasswordKeypadDialog({
    required this.initialValue,
    required this.title,
    required this.buildKeyboard,
    required this.buildConfirm,
  });

  final String initialValue;
  final String title;
  final Widget Function(_PasswordKeypadDialogState) buildKeyboard;
  final Widget Function(VoidCallback) buildConfirm;

  @override
  State<_PasswordKeypadDialog> createState() => _PasswordKeypadDialogState();
}

class _PasswordKeypadDialogState extends State<_PasswordKeypadDialog> {
  late final controller = TextEditingController(text: widget.initialValue);
  final focusNode = FocusNode();
  VirtualKeyboardMode mode = VirtualKeyboardMode.numeric;
  bool visible = false;

  @override
  void dispose() {
    controller.clear();
    controller.dispose();
    focusNode.dispose();
    super.dispose();
  }

  void insert(String text) {
    final selection = controller.selection;
    final start = selection.isValid ? selection.start : controller.text.length;
    final end = selection.isValid ? selection.end : controller.text.length;
    controller.value = TextEditingValue(
      text: controller.text.replaceRange(start, end, text),
      selection: TextSelection.collapsed(offset: start + text.length),
    );
    focusNode.requestFocus();
  }

  void backspace() {
    final selection = controller.selection;
    if (selection.isValid && !selection.isCollapsed) {
      insert('');
    } else {
      final end = selection.isValid ? selection.end : controller.text.length;
      if (end > 0) {
        final preceding = controller.text.substring(0, end).characters.last;
        controller.selection = TextSelection(
          baseOffset: end - preceding.length,
          extentOffset: end,
        );
        insert('');
      }
    }
    focusNode.requestFocus();
  }

  void clear() {
    controller.clear();
    focusNode.requestFocus();
  }

  void selectMode(VirtualKeyboardMode value) {
    setState(() => mode = value);
    focusNode.requestFocus();
  }

  void confirm() => Navigator.of(context).pop(controller.text);

  @override
  Widget build(BuildContext context) {
    final tokens = WalletSkinTokens.of(context);
    return Dialog(
      key: const Key('passwordKeypadDialog'),
      backgroundColor: skinDialogBackground(context),
      shape: skinDialogShape(context),
      insetPadding: const EdgeInsets.all(12),
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: 562,
          maxHeight: max(0, MediaQuery.sizeOf(context).height - 48),
        ),
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      key: const Key('passwordKeypadInput'),
                      selectAllOnFocus: false,
                      controller: controller,
                      focusNode: focusNode,
                      autofocus: true,
                      keyboardType: TextInputType.none,
                      autocorrect: false,
                      enableSuggestions: false,
                      smartDashesType: SmartDashesType.disabled,
                      smartQuotesType: SmartQuotesType.disabled,
                      obscureText: !visible,
                      onSubmitted: (_) => confirm(),
                      decoration: InputDecoration(
                        labelText: widget.title,
                        filled: true,
                        fillColor:
                            tokens.isRetro ? Colors.white : tokens.surface,
                        border: const OutlineInputBorder(),
                        suffixIcon: IconButton(
                          key: const Key('passwordKeypadVisibility'),
                          tooltip:
                              visible ? 'Скрыть пароль' : 'Показать пароль',
                          icon: Icon(visible
                              ? Icons.visibility_off
                              : Icons.visibility),
                          onPressed: () => setState(() => visible = !visible),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  SizedBox.square(
                    dimension: 48,
                    child: widget.buildConfirm(confirm),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              widget.buildKeyboard(this),
            ],
          ),
        ),
      ),
    );
  }
}

class PasswordField extends StatelessWidget {
  const PasswordField({
    required this.controller,
    required this.label,
    required this.visible,
    required this.onToggle,
    this.onChanged,
    this.onSubmitted,
    this.onTap,
    this.compact = false,
    this.allowCopy = false,
    super.key,
  });

  final TextEditingController controller;
  final String label;
  final bool visible;
  final VoidCallback onToggle;
  final ValueChanged<String>? onChanged;
  final ValueChanged<String>? onSubmitted;
  final VoidCallback? onTap;
  final bool compact;
  final bool allowCopy;

  Future<void> showCopyMenu(BuildContext context, Offset position) async {
    if (controller.text.isEmpty) return;
    final overlay = Overlay.of(context).context.findRenderObject() as RenderBox;
    final copy = await showSkinMenu<bool>(
      context: context,
      position: RelativeRect.fromRect(
        overlay.globalToLocal(position) & const Size(1, 1),
        Offset.zero & overlay.size,
      ),
      items: const [
        PopupMenuItem(value: true, child: Text('Copy')),
      ],
    );
    if (copy == true) await copyCardFieldValue(controller.text);
  }

  @override
  Widget build(BuildContext context) {
    final field = TextField(
      controller: controller,
      obscureText: !visible,
      autocorrect: false,
      enableSuggestions: false,
      readOnly: onTap != null,
      onTap: onTap,
      enableInteractiveSelection: onTap == null,
      keyboardType:
          onTap == null ? TextInputType.visiblePassword : TextInputType.none,
      textCapitalization: TextCapitalization.none,
      smartDashesType: SmartDashesType.disabled,
      smartQuotesType: SmartQuotesType.disabled,
      onChanged: onChanged,
      onSubmitted: onSubmitted,
      contextMenuBuilder: allowCopy
          ? (context, editableText) => AdaptiveTextSelectionToolbar.buttonItems(
                anchors: editableText.contextMenuAnchors,
                buttonItems: [
                  if (controller.text.isNotEmpty)
                    ContextMenuButtonItem(
                      label: 'Copy',
                      onPressed: () {
                        editableText.hideToolbar();
                        unawaited(copyCardFieldValue(controller.text));
                      },
                    ),
                  ...editableText.contextMenuButtonItems.where(
                    (item) =>
                        item.type != ContextMenuButtonType.copy &&
                        item.type != ContextMenuButtonType.cut,
                  ),
                ],
              )
          : (context, editableText) =>
              AdaptiveTextSelectionToolbar.editableText(
                editableTextState: editableText,
              ),
      decoration: InputDecoration(
        labelText: label,
        border: const OutlineInputBorder(),
        isDense: compact,
        contentPadding: compact
            ? const EdgeInsets.symmetric(horizontal: 12, vertical: 8)
            : null,
        suffixIconConstraints: compact
            ? const BoxConstraints.tightFor(width: 40, height: 40)
            : null,
        suffixIcon: IconButton(
          padding: compact ? EdgeInsets.zero : null,
          tooltip: visible ? 'Скрыть' : 'Показать',
          icon: Icon(visible ? Icons.visibility_off : Icons.visibility),
          onPressed: onToggle,
        ),
      ),
    );
    final content = onTap != null && allowCopy
        ? Listener(
            onPointerDown: (event) {
              if (event.buttons & kSecondaryMouseButton != 0) {
                unawaited(showCopyMenu(context, event.position));
              }
            },
            child: GestureDetector(
              onLongPressStart: (details) =>
                  showCopyMenu(context, details.globalPosition),
              child: field,
            ),
          )
        : field;
    return compact ? SizedBox(height: 42, child: content) : content;
  }
}

class CountBadgeButton extends StatelessWidget {
  const CountBadgeButton({
    required this.icon,
    required this.label,
    required this.count,
    required this.onPressed,
    super.key,
  });

  final IconData icon;
  final String label;
  final int count;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    return Stack(
      clipBehavior: Clip.none,
      children: [
        OutlinedButton.icon(
          onPressed: onPressed,
          icon: Icon(icon, size: 18),
          label: Text(label),
        ),
        if (count > 0)
          Positioned(
            right: -5,
            top: -7,
            child: Container(
              constraints: const BoxConstraints(minWidth: 18, minHeight: 18),
              padding: const EdgeInsets.symmetric(horizontal: 5),
              decoration: BoxDecoration(
                color: Theme.of(context).colorScheme.error,
                borderRadius: BorderRadius.circular(999),
              ),
              child: Text(
                count > 99 ? '99+' : '$count',
                textAlign: TextAlign.center,
                style: TextStyle(
                  color: Theme.of(context).colorScheme.onError,
                  fontSize: 11,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          ),
      ],
    );
  }
}

class CardFieldValuesList extends StatefulWidget {
  const CardFieldValuesList({
    required this.fields,
    required this.item,
    required this.foreground,
    required this.revealed,
    required this.onToggle,
    super.key,
  });

  final List<FieldDefinition> fields;
  final SecretItem item;
  final Color foreground;
  final Set<String> revealed;
  final void Function(String revealKey, bool isRevealed) onToggle;

  @override
  State<CardFieldValuesList> createState() => _CardFieldValuesListState();
}

class _CardFieldValuesListState extends State<CardFieldValuesList> {
  final ScrollController controller = ScrollController();

  @override
  void didUpdateWidget(covariant CardFieldValuesList oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.item.id == widget.item.id) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && controller.hasClients) controller.jumpTo(0);
    });
  }

  @override
  void dispose() {
    controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final populatedFields = widget.fields
        .where(
          (field) =>
              field.id != spbDescriptionFieldId &&
              (widget.item.values[field.id] ?? '').isNotEmpty,
        )
        .toList();
    return Scrollbar(
      key: const Key('cardFieldsScrollbar'),
      controller: controller,
      thumbVisibility: true,
      child: ListView(
        controller: controller,
        padding: const EdgeInsets.only(right: 10),
        children: [
          for (final field in populatedFields)
            Builder(
              key: ValueKey('${widget.item.id}:${field.id}'),
              builder: (context) {
                final revealKey = '${widget.item.id}:${field.id}';
                final isRevealed = widget.revealed.contains(revealKey);
                final value = widget.item.values[field.id]!;
                final secret = fieldDefinitionIsSecret(field);
                return FieldValueRow(
                  label: field.label,
                  value: fieldDisplayValue(field, value, revealed: isRevealed),
                  copyValue: value,
                  foreground: widget.foreground,
                  secret: secret,
                  revealed: isRevealed,
                  onToggle: secret
                      ? () => widget.onToggle(revealKey, isRevealed)
                      : null,
                );
              },
            ),
        ],
      ),
    );
  }
}

class FieldValueRow extends StatefulWidget {
  const FieldValueRow({
    required this.label,
    required this.value,
    required this.copyValue,
    required this.foreground,
    this.secret = false,
    this.revealed = false,
    this.onToggle,
    super.key,
  });

  final String label;
  final String value;
  final String copyValue;
  final Color foreground;
  final bool secret;
  final bool revealed;
  final VoidCallback? onToggle;

  @override
  State<FieldValueRow> createState() => _FieldValueRowState();
}

class _FieldValueRowState extends State<FieldValueRow> {
  Timer? copiedTimer;
  bool copied = false;

  @override
  void dispose() {
    copiedTimer?.cancel();
    super.dispose();
  }

  Future<void> copyValue() async {
    await copyCardFieldValue(widget.copyValue);
    if (!mounted) return;
    copiedTimer?.cancel();
    setState(() => copied = true);
    copiedTimer = Timer(const Duration(seconds: 10), () {
      if (mounted) setState(() => copied = false);
    });
  }

  Future<void> showCopyMenu(LongPressStartDetails details) async {
    final overlay = Overlay.of(context).context.findRenderObject() as RenderBox;
    final picked = await showSkinMenu<String>(
      context: context,
      position: RelativeRect.fromRect(
        overlay.globalToLocal(details.globalPosition) & const Size(1, 1),
        Offset.zero & overlay.size,
      ),
      items: const [
        PopupMenuItem(
          value: 'copy',
          child: ContextMenuLabel('Копировать', icon: Icons.content_copy),
        ),
      ],
    );
    if (picked == 'copy') await copyValue();
  }

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: copyValue,
        onLongPressStart: showCopyMenu,
        child: Container(
          margin: const EdgeInsets.only(bottom: 8),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          decoration: BoxDecoration(
            color: Colors.white.withValues(alpha: 0.44),
            borderRadius: BorderRadius.circular(8),
            border: Border.all(
              color: widget.foreground.withValues(alpha: 0.10),
            ),
          ),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      widget.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: widget.foreground.withValues(alpha: 0.62),
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 3),
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxHeight: 180),
                      child: SingleChildScrollView(
                        primary: false,
                        child: Text(
                          widget.value,
                          style: TextStyle(
                            color: widget.foreground,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              IconButton(
                tooltip: copied ? 'Скопировано' : 'Копировать',
                icon: Icon(copied ? Icons.check : Icons.copy),
                onPressed: copyValue,
              ),
              if (widget.secret && widget.onToggle != null)
                IconButton(
                  tooltip: widget.revealed ? 'Скрыть' : 'Показать',
                  icon: Icon(
                    widget.revealed ? Icons.visibility_off : Icons.visibility,
                  ),
                  onPressed: widget.onToggle,
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class SpbPanel extends StatelessWidget {
  const SpbPanel({required this.title, required this.children, super.key});

  final String title;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    return Card(
      elevation: 0,
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            color: const Color(0xffb9cee4),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            child: Text(
              title,
              style: const TextStyle(fontWeight: FontWeight.w700),
            ),
          ),
          ...children,
        ],
      ),
    );
  }
}

class IconPickerField extends StatelessWidget {
  const IconPickerField({
    required this.label,
    required this.iconId,
    required this.onChanged,
    super.key,
  });

  final String label;
  final String iconId;
  final ValueChanged<String> onChanged;

  @override
  Widget build(BuildContext context) {
    final icon = iconById(iconId);
    return Row(
      children: [
        CircleAvatar(child: Icon(templateIconGlyph(icon.id), size: 20)),
        const SizedBox(width: 10),
        Expanded(
          child: OutlinedButton.icon(
            onPressed: () async {
              final picked = await showIconPickerDialog(context, iconId);
              if (picked != null) onChanged(picked);
            },
            icon: Icon(templateIconGlyph(icon.id), size: 18),
            label: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              softWrap: false,
            ),
            style: OutlinedButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: 12),
            ),
          ),
        ),
      ],
    );
  }
}

class _IconPickerScrollbar extends StatefulWidget {
  const _IconPickerScrollbar({
    required this.builder,
    required this.scrollbarKey,
  });

  final Widget Function(ScrollController controller) builder;
  final Key scrollbarKey;

  @override
  State<_IconPickerScrollbar> createState() => _IconPickerScrollbarState();
}

class _IconPickerScrollbarState extends State<_IconPickerScrollbar> {
  final ScrollController _controller = ScrollController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scrollbar(
      key: widget.scrollbarKey,
      controller: _controller,
      thumbVisibility: true,
      trackVisibility: true,
      interactive: true,
      child: widget.builder(_controller),
    );
  }
}

bool useFullScreenIconPicker(BuildContext context) {
  return defaultTargetPlatform == TargetPlatform.android ||
      MediaQuery.sizeOf(context).width < 700;
}

Widget iconPickerDialogTitle(BuildContext context, String title) {
  return FittedBox(
    fit: BoxFit.scaleDown,
    alignment: Alignment.centerLeft,
    child: Text(
      title,
      maxLines: 1,
      softWrap: false,
      style: Theme.of(context).dialogTheme.titleTextStyle ??
          Theme.of(context).textTheme.headlineSmall,
    ),
  );
}

Widget adaptiveIconPickerDialog(
  BuildContext context, {
  required Key key,
  required String title,
  required Widget content,
  required bool fullScreen,
}) {
  final closeButton = SpbGradientActionButton(
    key: const Key('iconPickerCloseButton'),
    icon: Icons.close,
    tooltip: 'Закрыть',
    colors: const [Color(0xffff5a5f), Color(0xffa90000)],
    onTap: () => Navigator.pop(context),
  );
  if (!fullScreen) {
    return AlertDialog(
      key: key,
      title: Text(title),
      content: content,
      actions: [closeButton],
    );
  }
  return Dialog.fullscreen(
    key: key,
    child: SafeArea(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(24, 20, 24, 12),
            child: iconPickerDialogTitle(context, title),
          ),
          Expanded(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 24),
              child: content,
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(8, 4, 8, 8),
            child: Align(
              alignment: Alignment.centerRight,
              child: closeButton,
            ),
          ),
        ],
      ),
    ),
  );
}

Future<String?> showIconPickerDialog(
  BuildContext context,
  String selectedIconId, {
  bool fullScreenOnNarrow = false,
}) {
  final fullScreen = fullScreenOnNarrow && useFullScreenIconPicker(context);
  return showDialog<String>(
    context: context,
    builder: (context) => adaptiveIconPickerDialog(
      context,
      key: const Key('pictogramPickerDialog'),
      title: 'Все пиктограммы',
      fullScreen: fullScreen,
      content: SizedBox(
        width: fullScreen
            ? double.infinity
            : min(MediaQuery.of(context).size.width - 48, 560),
        height: fullScreen
            ? double.infinity
            : min(MediaQuery.of(context).size.height - 180, 420),
        child: _IconPickerScrollbar(
          scrollbarKey: const Key('pictogramPickerScrollbar'),
          builder: (controller) => GridView.builder(
            controller: controller,
            padding: const EdgeInsets.only(right: 12),
            gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
              maxCrossAxisExtent: 39,
              mainAxisSpacing: 6,
              crossAxisSpacing: 6,
            ),
            itemCount: templateIcons.length,
            itemBuilder: (context, index) {
              final icon = templateIcons[index];
              final selected = icon.id == selectedIconId;
              return Tooltip(
                message: icon.label,
                child: InkWell(
                  borderRadius: BorderRadius.circular(8),
                  onTap: () => Navigator.pop(context, icon.id),
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: selected
                          ? Theme.of(context).colorScheme.primaryContainer
                          : Theme.of(context).colorScheme.surface,
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(
                        color: selected
                            ? Theme.of(context).colorScheme.primary
                            : Theme.of(context).dividerColor,
                      ),
                    ),
                    child: Center(
                      child: Icon(templateIconGlyph(icon.id), size: 18),
                    ),
                  ),
                ),
              );
            },
          ),
        ),
      ),
    ),
  );
}

Future<String?> showSpbOriginalIconPickerDialog(
  BuildContext context,
  String selectedIconId, {
  bool fullScreenOnNarrow = false,
}) async {
  final iconAssets = await loadSpb64PngIconAssets();
  if (!context.mounted) return null;
  final fullScreen = fullScreenOnNarrow && useFullScreenIconPicker(context);
  return showDialog<String>(
    context: context,
    builder: (context) => adaptiveIconPickerDialog(
      context,
      key: const Key('spbIconPickerDialog'),
      title: 'Иконки SPB Wallet',
      fullScreen: fullScreen,
      content: SizedBox(
        width: fullScreen
            ? double.infinity
            : min(MediaQuery.of(context).size.width - 48, 620),
        height: fullScreen
            ? double.infinity
            : min(MediaQuery.of(context).size.height - 180, 460),
        child: _IconPickerScrollbar(
          scrollbarKey: const Key('spbIconPickerScrollbar'),
          builder: (controller) => GridView.builder(
            controller: controller,
            padding: const EdgeInsets.only(right: 12),
            gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
              maxCrossAxisExtent: 61.5,
              childAspectRatio: 1,
              mainAxisSpacing: 7,
              crossAxisSpacing: 7,
            ),
            itemCount: iconAssets.length,
            itemBuilder: (context, index) {
              final iconId = iconAssets[index];
              final asset = iconId;
              final selected = iconId == selectedIconId;
              final fileName =
                  iconId.startsWith('spb://') ? iconId.substring(6) : iconId;
              return Tooltip(
                message: fileName,
                child: InkWell(
                  onTap: () => Navigator.pop(context, iconId),
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: selected
                          ? Theme.of(context).colorScheme.primaryContainer
                          : Theme.of(context).colorScheme.surface,
                      border: Border.all(
                        color: selected
                            ? Theme.of(context).colorScheme.primary
                            : Theme.of(context).dividerColor,
                      ),
                      borderRadius: BorderRadius.circular(7),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.all(6),
                      child: spbPackedImage(
                        asset,
                        width: 42,
                        height: 42,
                        fit: BoxFit.contain,
                        fallback: const Icon(Icons.image_outlined, size: 30),
                      ),
                    ),
                  ),
                ),
              );
            },
          ),
        ),
      ),
    ),
  );
}

Future<String?> showThirdPartyIconPickerDialog(
  BuildContext context, {
  bool fullScreenOnNarrow = false,
  bool hideSearch = false,
}) async {
  final iconAssets = await loadThirdPartyIconAssets();
  if (!context.mounted) return null;
  final fullScreen = fullScreenOnNarrow && useFullScreenIconPicker(context);
  var visible = iconAssets;
  return showDialog<String>(
    context: context,
    builder: (context) => StatefulBuilder(
      builder: (context, setDialogState) => adaptiveIconPickerDialog(
        context,
        key: const Key('thirdPartyIconPickerDialog'),
        title: 'Сторонние иконки',
        fullScreen: fullScreen,
        content: SizedBox(
          width: fullScreen
              ? double.infinity
              : min(MediaQuery.of(context).size.width - 48, 660),
          height: fullScreen
              ? double.infinity
              : min(MediaQuery.of(context).size.height - 180, 520),
          child: Column(
            children: [
              if (!hideSearch) ...[
                TextField(
                  key: const Key('thirdPartyIconSearch'),
                  decoration: const InputDecoration(
                    hintText: 'Поиск по имени файла',
                    prefixIcon: Icon(Icons.search),
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                  onChanged: (query) {
                    final normalized = query.trim().toLowerCase();
                    setDialogState(() {
                      visible = normalized.isEmpty
                          ? iconAssets
                          : iconAssets
                              .where(
                                (entry) =>
                                    entry.toLowerCase().contains(normalized),
                              )
                              .toList(growable: false);
                    });
                  },
                ),
                const SizedBox(height: 10),
              ],
              Expanded(
                child: _IconPickerScrollbar(
                  scrollbarKey: const Key('thirdPartyIconPickerScrollbar'),
                  builder: (controller) => GridView.builder(
                    controller: controller,
                    padding: const EdgeInsets.only(right: 12),
                    gridDelegate:
                        const SliverGridDelegateWithMaxCrossAxisExtent(
                      maxCrossAxisExtent: 61.5,
                      childAspectRatio: 1,
                      mainAxisSpacing: 7,
                      crossAxisSpacing: 7,
                    ),
                    itemCount: visible.length,
                    itemBuilder: (context, index) {
                      final iconId = visible[index];
                      final bytes = thirdPartyIconPngs[iconId];
                      final fileName = iconId.split('/').last;
                      return Tooltip(
                        message: fileName,
                        child: InkWell(
                          onTap: () => Navigator.pop(context, iconId),
                          borderRadius: BorderRadius.circular(7),
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              color: Colors.white,
                              border: Border.all(
                                color: Theme.of(context).dividerColor,
                              ),
                              borderRadius: BorderRadius.circular(7),
                            ),
                            child: Padding(
                              padding: const EdgeInsets.all(6),
                              child: bytes == null
                                  ? const Icon(Icons.broken_image_outlined)
                                  : Image.memory(
                                      bytes,
                                      width: 42,
                                      height: 42,
                                      fit: BoxFit.contain,
                                      filterQuality: FilterQuality.medium,
                                    ),
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    ),
  );
}

Future<String?> showBrandIconPickerDialog(
  BuildContext context, {
  bool fullScreenOnNarrow = false,
}) async {
  final iconAssets = await loadBrandIconAssets();
  if (!context.mounted) return null;
  final fullScreen = fullScreenOnNarrow && useFullScreenIconPicker(context);
  var visible = iconAssets;
  return showDialog<String>(
    context: context,
    builder: (context) => StatefulBuilder(
      builder: (context, setDialogState) => adaptiveIconPickerDialog(
        context,
        key: const Key('brandIconPickerDialog'),
        title: 'Иконки брендов',
        fullScreen: fullScreen,
        content: SizedBox(
          width: fullScreen
              ? double.infinity
              : min(MediaQuery.of(context).size.width - 48, 660),
          height: fullScreen
              ? double.infinity
              : min(MediaQuery.of(context).size.height - 180, 520),
          child: Column(
            children: [
              TextField(
                key: const Key('brandIconSearch'),
                decoration: const InputDecoration(
                  hintText: 'Поиск бренда по имени файла',
                  prefixIcon: Icon(Icons.search),
                  border: OutlineInputBorder(),
                  isDense: true,
                ),
                onChanged: (query) {
                  final normalized = query.trim().toLowerCase();
                  setDialogState(() {
                    visible = normalized.isEmpty
                        ? iconAssets
                        : iconAssets
                            .where(
                              (entry) =>
                                  entry.toLowerCase().contains(normalized),
                            )
                            .toList(growable: false);
                  });
                },
              ),
              const SizedBox(height: 10),
              Expanded(
                child: _IconPickerScrollbar(
                  scrollbarKey: const Key('brandIconPickerScrollbar'),
                  builder: (controller) => GridView.builder(
                    controller: controller,
                    padding: const EdgeInsets.only(right: 12),
                    gridDelegate:
                        const SliverGridDelegateWithMaxCrossAxisExtent(
                      maxCrossAxisExtent: 61.5,
                      childAspectRatio: 1,
                      mainAxisSpacing: 7,
                      crossAxisSpacing: 7,
                    ),
                    itemCount: visible.length,
                    itemBuilder: (context, index) {
                      final iconId = visible[index];
                      final bytes = brandIconPngs[iconId];
                      final fileName = iconId.split('/').last;
                      return Tooltip(
                        message: fileName,
                        child: InkWell(
                          onTap: () => Navigator.pop(context, iconId),
                          borderRadius: BorderRadius.circular(7),
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              color: Colors.white,
                              border: Border.all(
                                color: Theme.of(context).dividerColor,
                              ),
                              borderRadius: BorderRadius.circular(7),
                            ),
                            child: Padding(
                              padding: const EdgeInsets.all(6),
                              child: bytes == null
                                  ? const Icon(Icons.broken_image_outlined)
                                  : Image.memory(
                                      bytes,
                                      width: 42,
                                      height: 42,
                                      fit: BoxFit.contain,
                                      filterQuality: FilterQuality.medium,
                                    ),
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    ),
  );
}

class SpbGrayPickerButton extends StatelessWidget {
  const SpbGrayPickerButton({
    required this.label,
    required this.icon,
    required this.tooltip,
    required this.onTap,
    this.compact = false,
    this.height = 48,
    super.key,
  });

  final String label;
  final IconData icon;
  final String tooltip;
  final VoidCallback? onTap;
  final bool compact;
  final double height;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: Opacity(
        opacity: onTap == null ? 0.48 : 1,
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            onTap: onTap,
            borderRadius: BorderRadius.circular(5),
            child: Ink(
              height: height,
              decoration: BoxDecoration(
                gradient: skinGrayGradient(context, const Color(0xff969696)),
                border: Border.all(color: skinGrayBorder(context)),
                borderRadius: BorderRadius.circular(5),
                boxShadow: skinGrayShadow(context),
              ),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(
                    icon,
                    size: compact ? 28 : 18,
                    color: skinGrayForeground(context),
                  ),
                  Padding(
                    padding: EdgeInsets.symmetric(horizontal: compact ? 2 : 4),
                    child: compact
                        ? FittedBox(
                            fit: BoxFit.scaleDown,
                            child: Text(
                              label,
                              maxLines: 1,
                              style: TextStyle(
                                  fontSize: 10,
                                  color: skinGrayForeground(context)),
                            ),
                          )
                        : Text(
                            label,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                                fontSize: 11,
                                color: skinGrayForeground(context)),
                          ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

typedef _CategoryEditorDraft = ({String name, String iconId, String colorId});

class CategoryEditorDialog extends StatefulWidget {
  const CategoryEditorDialog({
    required this.editing,
    required this.initialName,
    required this.initialIconId,
    this.initialColorId = 'template_white',
    this.allowDelete = true,
    super.key,
  });

  final bool editing;
  final String initialName;
  final String initialIconId;
  final String initialColorId;
  final bool allowDelete;

  @override
  State<CategoryEditorDialog> createState() => _CategoryEditorDialogState();
}

class _CategoryEditorDialogState extends State<CategoryEditorDialog> {
  late final TextEditingController name;
  final ScrollController editorScrollController = ScrollController();
  late String iconId;
  late String colorId;
  bool invalidName = false;

  @override
  void initState() {
    super.initState();
    name = TextEditingController(text: widget.initialName);
    iconId = widget.initialIconId;
    colorId = widget.initialColorId;
  }

  @override
  void dispose() {
    name.dispose();
    editorScrollController.dispose();
    super.dispose();
  }

  void save() {
    final value = buildDraft();
    if (value != null) Navigator.pop(context, value);
  }

  _CategoryEditorDraft? buildDraft() {
    final value = name.text.trim();
    if (value.isEmpty || value.contains('/') || value == '__delete__') {
      setState(() => invalidName = true);
      return null;
    }
    return (name: value, iconId: iconId, colorId: colorId);
  }

  @override
  Widget build(BuildContext context) {
    final mediaQuery = MediaQuery.of(context);
    final media = mediaQuery.size;
    final keyboardInset = mediaQuery.viewInsets.bottom;
    final availableHeight = max(0.0, media.height - keyboardInset);
    final fullScreen = Platform.isAndroid || media.width < 700;
    return AnimatedPadding(
      duration: const Duration(milliseconds: 180),
      curve: Curves.easeOut,
      padding: EdgeInsets.only(bottom: keyboardInset),
      child: Align(
        alignment: Alignment.center,
        child: Material(
          color: skinDialogBackground(context),
          elevation: 24,
          clipBehavior: Clip.antiAlias,
          shape: skinDialogShape(context),
          child: SizedBox(
            key: const Key('categoryEditorSurface'),
            width: fullScreen ? media.width : min(media.width - 24, 720),
            height: fullScreen
                ? availableHeight
                : min(max(0.0, availableHeight - 24), 620),
            child: Column(
              children: [
                Container(
                  height: 48,
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  decoration: skinDialogHeaderDecoration(context),
                  alignment: Alignment.centerLeft,
                  child: Text(
                    widget.editing ? 'Редактировать папку' : 'Новая папка',
                    key: const Key('categoryWindowTitle'),
                    style: const TextStyle(fontSize: 18),
                  ),
                ),
                Expanded(
                  child: ColoredBox(
                    color: WalletSkinTokens.of(context).isRetro
                        ? colorById(colorId).bg
                        : skinTileForPalette(
                            WalletSkinTokens.of(context),
                            colorById(colorId),
                          ).tile,
                    child: Scrollbar(
                      controller: editorScrollController,
                      thumbVisibility: true,
                      interactive: true,
                      child: SingleChildScrollView(
                        controller: editorScrollController,
                        padding: const EdgeInsets.fromLTRB(14, 14, 14, 18),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            SizedBox(
                              height: media.width < 700 ? 88 : 100,
                              child: Row(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  buildCategoryBoundIcon(),
                                  const SizedBox(width: 14),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.stretch,
                                      children: [
                                        EnsureVisibleWhenFocused(
                                          child: SizedBox(
                                            height: 45,
                                            child: TextField(
                                              key: const Key(
                                                  'categoryNameField'),
                                              controller: name,
                                              autofocus: true,
                                              onChanged: (_) => setState(
                                                  () => invalidName = false),
                                              onSubmitted: (_) => save(),
                                              decoration: InputDecoration(
                                                labelText: 'Название папки',
                                                hintText: widget.editing
                                                    ? 'Название папки'
                                                    : 'Введите имя папки',
                                                border:
                                                    const OutlineInputBorder(),
                                                isDense: true,
                                                contentPadding:
                                                    const EdgeInsets.symmetric(
                                                        horizontal: 12,
                                                        vertical: 8),
                                              ),
                                            ),
                                          ),
                                        ),
                                        const Spacer(),
                                        ColorPicker(
                                          value: colorId,
                                          label: 'Выбор цвета папки',
                                          showLabel: false,
                                          keyPrefix: 'categoryColor',
                                          stretch: true,
                                          onChanged: (value) =>
                                              setState(() => colorId = value),
                                        ),
                                      ],
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            if (invalidName) ...[
                              const SizedBox(height: 12),
                              const Text(
                                'Введите название папки без символа «/».',
                                style: TextStyle(color: Color(0xffa90000)),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
                Container(
                  height: 64,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 7,
                  ),
                  decoration: skinDialogFooterDecoration(context),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [
                      if (widget.editing && widget.allowDelete) ...[
                        SpbGradientActionButton(
                          key: const Key('categoryDeleteButton'),
                          icon: Icons.delete_outline,
                          tooltip: 'Удалить папку',
                          colors: const [Color(0xffffdc58), Color(0xffc58a00)],
                          onTap: () => Navigator.pop(context, (
                            name: '__delete__',
                            iconId: iconId,
                            colorId: colorId,
                          )),
                        ),
                        const SizedBox(width: 6),
                      ],
                      if (widget.editing || name.text.trim().isNotEmpty) ...[
                        SpbGradientActionButton(
                          key: const Key('categorySaveButton'),
                          icon: Icons.check,
                          tooltip: 'Сохранить папку',
                          colors: const [Color(0xff5bc96d), Color(0xff08772f)],
                          onTap: save,
                        ),
                        const SizedBox(width: 6),
                      ],
                      SpbGradientActionButton(
                        key: const Key('categoryCloseButton'),
                        icon: Icons.close,
                        tooltip: 'Закрыть без сохранения',
                        colors: const [Color(0xffff5a5f), Color(0xffa90000)],
                        onTap: () => Navigator.pop(context),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget buildCategoryBoundIcon() {
    return IconEditorTarget(
      onSelected: (value) => setState(() => iconId = value),
      onImage: applyImportedIcon,
      child: Container(
        key: const Key('categoryBoundIcon'),
        width: MediaQuery.sizeOf(context).width < 700 ? 88 : 100,
        height: MediaQuery.sizeOf(context).width < 700 ? 88 : 100,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: skinFrameFill(context),
          border: skinFrameBorder(context),
          borderRadius: BorderRadius.circular(skinFrameRadius(context, 5)),
          boxShadow: skinFrameShadow(context),
        ),
        child: templateIconWidget(
          iconId.isEmpty ? 'folder' : iconId,
          size: 88,
          color: templatePictogramColor(colorId),
        ),
      ),
    );
  }

  Future<void> pickSpbIcon() async {
    final picked = await showSpbOriginalIconPickerDialog(context, iconId);
    if (picked != null && mounted) setState(() => iconId = picked);
  }

  Future<void> pickPictogram() async {
    final picked = await showIconPickerDialog(context, iconId);
    if (picked != null && mounted) setState(() => iconId = picked);
  }

  Future<void> pickBrandIcon() async {
    final picked = await showBrandIconPickerDialog(context);
    if (picked == null || !mounted) return;
    final bytes = brandIconPngs[picked];
    if (bytes == null) return;
    setState(() => iconId = registerEmbeddedIcon(bytes));
  }

  Future<void> pickThirdPartyIcon() async {
    final picked = await showThirdPartyIconPickerDialog(context);
    if (picked == null || !mounted) return;
    final bytes = thirdPartyIconPngs[picked];
    if (bytes == null) return;
    setState(() => iconId = registerEmbeddedIcon(bytes));
  }

  Future<void> pickCustomIconFile() async {
    final picked = await pickUserIconFile(context);
    if (picked == null || !mounted) return;
    await applyImportedIcon(picked.bytes, picked.fileName);
  }

  Future<void> applyImportedIcon(Uint8List pngBytes, String fileName) async {
    final registration = await registerUserThirdPartyIconWithFeedback(
      context,
      pngBytes,
      fileName,
    );
    if (registration == null || !mounted) return;
    setState(() => iconId = registerEmbeddedIcon(registration.bytes));
  }
}

enum CardPreviewAction { back, edit, delete }

class CardPreviewDialog extends StatefulWidget {
  const CardPreviewDialog({
    required this.item,
    required this.template,
    this.loadAttachmentBytes,
    this.onAddAttachment,
    super.key,
  });

  final SecretItem item;
  final CardTemplate template;
  final Future<List<int>> Function(String attachmentId)? loadAttachmentBytes;
  final Future<SecretItem?> Function(SecretItem item)? onAddAttachment;

  @override
  State<CardPreviewDialog> createState() => _CardPreviewDialogState();
}

class _CardPreviewDialogState extends State<CardPreviewDialog> {
  final Set<String> revealedFields = {};
  late SecretItem currentItem;
  Offset? lastAttachmentPressPosition;
  Timer? backgroundLongPressTimer;
  int? backgroundLongPressPointer;
  Offset? backgroundLongPressOrigin;

  ImageProvider? get backgroundImage {
    final encoded = currentItem.backgroundImageBase64;
    if (encoded == null || encoded.isEmpty) return null;
    try {
      return MemoryImage(base64Decode(encoded));
    } catch (_) {
      return null;
    }
  }

  @override
  void initState() {
    super.initState();
    currentItem = widget.item;
  }

  @override
  void dispose() {
    backgroundLongPressTimer?.cancel();
    super.dispose();
  }

  String allCardText() {
    final lines = <String>[
      'Название:',
      currentItem.title,
      if (currentItem.category.trim().isNotEmpty) ...[
        'Категория:',
        currentItem.category,
      ],
    ];
    for (final field in fieldsForItem(widget.template, currentItem)) {
      final value = currentItem.values[field.id]?.trim() ?? '';
      if (value.isNotEmpty) lines.addAll(['${field.label}:', value]);
    }
    return lines.join('\n');
  }

  bool pointIsInsidePreviewTextField(Offset globalPosition) {
    var inside = false;
    void visit(Element element) {
      if (inside) return;
      if (element.widget is EditableText) {
        final renderObject = element.renderObject;
        if (renderObject is RenderBox && renderObject.hasSize) {
          final bounds = Rect.fromPoints(
              renderObject.localToGlobal(Offset.zero),
              renderObject
                  .localToGlobal(renderObject.size.bottomRight(Offset.zero)));
          inside = bounds.contains(globalPosition);
        }
      }
      if (!inside) element.visitChildren(visit);
    }

    (context as Element).visitChildren(visit);
    return inside;
  }

  SecretAttachment? previewAttachmentAt(Offset globalPosition) =>
      attachmentAtGlobalPosition(
        context,
        globalPosition,
        availableAttachments,
        const [
          'cardPreviewAttachment-',
          'cardPreviewInlineAttachment-',
        ],
      );

  bool get hasBackgroundImage =>
      currentItem.backgroundImageBase64?.isNotEmpty == true;

  bool pointIsInsidePreviewIcon(Offset globalPosition) =>
      globalPositionIsInsideKey(
        context,
        globalPosition,
        const Key('cardPreviewIcon'),
      );

  void cancelBackgroundLongPress() {
    backgroundLongPressTimer?.cancel();
    backgroundLongPressTimer = null;
    backgroundLongPressPointer = null;
    backgroundLongPressOrigin = null;
  }

  void handlePreviewPointerDown(PointerDownEvent event) {
    final attachment = previewAttachmentAt(event.position);
    if (event.buttons & kSecondaryMouseButton != 0) {
      if (pointIsInsidePreviewTextField(event.position)) return;
      if (attachment != null) {
        lastAttachmentPressPosition = event.position;
        unawaited(handleAttachmentLongPress(attachment));
      } else if (hasBackgroundImage &&
          !pointIsInsidePreviewIcon(event.position)) {
        unawaited(showBackgroundImageMenu(event.position));
      } else {
        unawaited(showCopyAllMenu(event.position));
      }
      return;
    }
    final isPrimaryPointer = event.buttons & kPrimaryMouseButton != 0 ||
        event.kind == PointerDeviceKind.touch;
    if (!usesAttachmentContextMenu ||
        !isPrimaryPointer ||
        !hasBackgroundImage ||
        attachment != null ||
        pointIsInsidePreviewTextField(event.position) ||
        pointIsInsidePreviewIcon(event.position)) {
      return;
    }
    cancelBackgroundLongPress();
    backgroundLongPressPointer = event.pointer;
    backgroundLongPressOrigin = event.position;
    backgroundLongPressTimer = Timer(kLongPressTimeout, () {
      final position = backgroundLongPressOrigin;
      cancelBackgroundLongPress();
      if (position != null && mounted) {
        unawaited(showBackgroundImageMenu(position));
      }
    });
  }

  void handlePreviewPointerMove(PointerMoveEvent event) {
    if (event.pointer != backgroundLongPressPointer) return;
    final origin = backgroundLongPressOrigin;
    if (origin != null && (event.position - origin).distance > kTouchSlop) {
      cancelBackgroundLongPress();
    }
  }

  void handlePreviewPointerEnd(PointerEvent event) {
    if (event.pointer == backgroundLongPressPointer) {
      cancelBackgroundLongPress();
    }
  }

  Future<void> showCopyAllMenu(Offset globalPosition) async {
    final overlay = Overlay.of(context).context.findRenderObject() as RenderBox;
    final selected = await showSkinMenu<String>(
      context: context,
      position: RelativeRect.fromRect(
        overlay.globalToLocal(globalPosition) & const Size(1, 1),
        Offset.zero & overlay.size,
      ),
      items: const [
        PopupMenuItem(
          key: Key('copyAllCardFieldsAction'),
          value: 'copyAll',
          child: ContextMenuLabel('Скопировать всё', icon: Icons.content_copy),
        ),
      ],
    );
    if (!mounted || selected != 'copyAll') return;
    await copySensitiveText(allCardText());
  }

  List<SecretAttachment> get availableAttachments => currentItem.attachments
      .where(
        (attachment) => !attachment.deleted && attachment.decodeError == null,
      )
      .toList(growable: false);

  Future<Uint8List> attachmentBytes(SecretAttachment attachment) async {
    if (attachment.pendingBytes != null) {
      return Uint8List.fromList(attachment.pendingBytes!);
    }
    final loader = widget.loadAttachmentBytes;
    if (loader == null || attachment.id.isEmpty) return Uint8List(0);
    return Uint8List.fromList(await loader(attachment.id));
  }

  Future<void> previewAttachment(SecretAttachment attachment) async {
    try {
      final bytes = await attachmentBytes(attachment);
      if (bytes.isEmpty) return;
      if (!mounted) return;
      await openAttachmentBytesWithSystem(attachment.fileName, bytes);
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Не удалось открыть вложение: $error')),
      );
    }
  }

  Future<void> saveAttachment(SecretAttachment attachment) async {
    try {
      final bytes = await attachmentBytes(attachment);
      if (bytes.isEmpty) return;
      final export = gallerySafeAttachmentExport(attachment.fileName, bytes);
      final path = await FilePicker.platform.saveFile(
        dialogTitle: 'Сохранить вложение',
        fileName: export.fileName,
        bytes: Platform.isAndroid || Platform.isIOS ? export.bytes : null,
        lockParentWindow: true,
      );
      if (path != null && !Platform.isAndroid && !Platform.isIOS) {
        ensureTargetIsNotActiveVault(path);
        await writeBytesAtomically(File(path), export.bytes);
      }
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Не удалось сохранить вложение: $error')),
      );
    }
  }

  Future<void> copyAttachment(SecretAttachment attachment) async {
    try {
      final bytes = await attachmentBytes(attachment);
      if (bytes.isEmpty) return;
      await copyAttachmentBytesToClipboard(attachment.fileName, bytes);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Вложение скопировано')),
      );
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Не удалось скопировать вложение: $error')),
      );
    }
  }

  Future<void> shareAttachment(SecretAttachment attachment) async {
    try {
      final bytes = await attachmentBytes(attachment);
      if (bytes.isEmpty) return;
      await shareAttachmentBytesWithSystem(attachment.fileName, bytes);
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Не удалось поделиться вложением: $error')),
      );
    }
  }

  Uint8List backgroundImageBytes() {
    final encoded = currentItem.backgroundImageBase64;
    if (encoded == null || encoded.isEmpty) return Uint8List(0);
    return base64Decode(encoded);
  }

  Future<void> saveBackgroundImage() async {
    try {
      final bytes = backgroundImageBytes();
      if (bytes.isEmpty) return;
      final path = await FilePicker.platform.saveFile(
        dialogTitle: 'Сохранить изображение',
        fileName: cardBackgroundImageFileName(currentItem.title, bytes),
        bytes: Platform.isAndroid || Platform.isIOS ? bytes : null,
        lockParentWindow: true,
      );
      if (path != null && !Platform.isAndroid && !Platform.isIOS) {
        ensureTargetIsNotActiveVault(path);
        await writeBytesAtomically(File(path), bytes);
      }
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Не удалось сохранить изображение: $error')),
      );
    }
  }

  Future<void> copyBackgroundImage() async {
    try {
      final bytes = backgroundImageBytes();
      if (bytes.isEmpty) return;
      final fileName = cardBackgroundImageFileName(currentItem.title, bytes);
      await copyAttachmentBytesToClipboard(fileName, bytes);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Изображение скопировано')),
      );
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Не удалось скопировать изображение: $error')),
      );
    }
  }

  Future<void> shareBackgroundImage() async {
    try {
      final bytes = backgroundImageBytes();
      if (bytes.isEmpty) return;
      final fileName = cardBackgroundImageFileName(currentItem.title, bytes);
      await shareAttachmentBytesWithSystem(fileName, bytes);
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Не удалось поделиться изображением: $error')),
      );
    }
  }

  Future<void> showBackgroundImageMenu(Offset globalPosition) async {
    final selected = await showAttachmentContextMenu(
      context,
      globalPosition,
      allowCopy: true,
      allowShare: supportsAttachmentSharing,
    );
    if (!mounted) return;
    switch (selected) {
      case AttachmentContextAction.saveAs:
        await saveBackgroundImage();
        break;
      case AttachmentContextAction.copy:
        await copyBackgroundImage();
        break;
      case AttachmentContextAction.share:
        await shareBackgroundImage();
        break;
      case null:
        break;
    }
  }

  Future<void> handleAttachmentLongPress(
    SecretAttachment attachment,
  ) async {
    if (!usesAttachmentContextMenu) {
      await previewAttachment(attachment);
      return;
    }
    final media = MediaQuery.sizeOf(context);
    final selected = await showAttachmentContextMenu(
      context,
      lastAttachmentPressPosition ?? Offset(media.width / 2, media.height / 2),
      allowCopy: attachmentCanBeCopied(attachment.fileName),
      allowShare: supportsAttachmentSharing,
    );
    if (!mounted) return;
    switch (selected) {
      case AttachmentContextAction.saveAs:
        await saveAttachment(attachment);
        break;
      case AttachmentContextAction.copy:
        await copyAttachment(attachment);
        break;
      case AttachmentContextAction.share:
        await shareAttachment(attachment);
        break;
      case null:
        break;
    }
  }

  Future<void> chooseAttachmentToSave() async {
    final source = availableAttachments;
    if (source.isEmpty) return;
    if (source.length == 1) {
      await saveAttachment(source.single);
      return;
    }
    final selected = await showDialog<SecretAttachment>(
      context: context,
      builder: (context) => SimpleDialog(
        title: const Text('Сохранить вложение'),
        children: [
          for (final attachment in source)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(context, attachment),
              child: Text(attachment.fileName),
            ),
        ],
      ),
    );
    if (selected != null) await saveAttachment(selected);
  }

  Widget previewAttachmentNames() {
    final files = availableAttachments.where(
      (attachment) => !attachmentHasInlinePreview(attachment.fileName),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final attachment in files)
          Material(
            key: ValueKey('cardPreviewAttachment-${attachment.fileName}'),
            color: Colors.transparent,
            child: InkWell(
              onTapDown: (details) =>
                  lastAttachmentPressPosition = details.globalPosition,
              onTap: () => previewAttachment(attachment),
              onLongPress: () => handleAttachmentLongPress(attachment),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 7),
                child: Row(
                  children: [
                    const Icon(Icons.attach_file, size: 19),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        attachment.fileName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          decoration: TextDecoration.underline,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
      ],
    );
  }

  Widget inlineAttachmentPreview(
    SecretAttachment attachment,
    Color background,
  ) {
    return FutureBuilder<Uint8List>(
      future: attachmentBytes(attachment),
      builder: (context, snapshot) {
        final bytes = snapshot.data;
        Widget content;
        if (bytes == null) {
          content = const SizedBox(
            height: 72,
            child: Center(child: CircularProgressIndicator()),
          );
        } else if (attachmentIsPdf(attachment.fileName)) {
          content = InlinePdfAttachmentPreview(bytes: bytes);
        } else if (attachmentIsCopyableImage(attachment.fileName)) {
          content = ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 320),
            child: Image.memory(
              bytes,
              width: double.infinity,
              fit: BoxFit.contain,
              errorBuilder: (_, __, ___) =>
                  const Center(child: Icon(Icons.broken_image_outlined)),
            ),
          );
        } else if (attachmentIsCopyableText(attachment.fileName)) {
          content = selectableTextAttachmentPreview(
            attachment.fileName,
            bytes,
            key: ValueKey(
              'cardPreviewInlineText-${attachment.fileName}',
            ),
          );
        } else {
          return const SizedBox.shrink();
        }
        final header = Padding(
          padding: const EdgeInsets.all(8),
          child: Text(
            attachment.fileName,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontWeight: FontWeight.w600),
          ),
        );
        final isText = attachmentIsCopyableText(attachment.fileName);
        return Padding(
          key: ValueKey('cardPreviewInlineAttachment-${attachment.fileName}'),
          padding: const EdgeInsets.only(top: 10),
          child: Material(
            color: background.withValues(alpha: 0.9),
            shape: RoundedRectangleBorder(
              side: const BorderSide(color: Color(0xff82929d)),
              borderRadius: BorderRadius.circular(4),
            ),
            child: isText
                ? Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      InkWell(
                        key: ValueKey(
                          'cardPreviewInlineHeader-${attachment.fileName}',
                        ),
                        onTapDown: (details) => lastAttachmentPressPosition =
                            details.globalPosition,
                        onTap: () => previewAttachment(attachment),
                        onLongPress: () =>
                            handleAttachmentLongPress(attachment),
                        child: header,
                      ),
                      content,
                    ],
                  )
                : InkWell(
                    onTapDown: (details) =>
                        lastAttachmentPressPosition = details.globalPosition,
                    onTap: () => previewAttachment(attachment),
                    onLongPress: () => handleAttachmentLongPress(attachment),
                    child: Padding(
                      padding: const EdgeInsets.all(8),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Text(
                            attachment.fileName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontWeight: FontWeight.w600),
                          ),
                          const SizedBox(height: 6),
                          content,
                        ],
                      ),
                    ),
                  ),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.sizeOf(context);
    final fullScreen = Platform.isAndroid || media.width < 700;
    final color = itemDisplayColor(currentItem, widget.template);
    final visibleFields = fieldsForItem(
      widget.template,
      currentItem,
    ).where(
      (field) => cardFieldValueIsPopulated(currentItem.values[field.id] ?? ''),
    );
    final orderedVisibleFields = [
      ...visibleFields.where((field) => field.type != 'multiline_note'),
      ...visibleFields.where((field) => field.type == 'multiline_note'),
    ];
    return Align(
      alignment: Alignment.center,
      child: Material(
        color: skinDialogBackground(context),
        elevation: 24,
        clipBehavior: Clip.antiAlias,
        shape: skinDialogShape(context),
        child: SizedBox(
          key: const Key('cardPreviewSurface'),
          width: fullScreen ? media.width : min(media.width - 24, 720),
          height: fullScreen ? media.height : min(media.height - 24, 760),
          child: Listener(
            behavior: HitTestBehavior.opaque,
            onPointerDown: handlePreviewPointerDown,
            onPointerMove: handlePreviewPointerMove,
            onPointerUp: handlePreviewPointerEnd,
            onPointerCancel: handlePreviewPointerEnd,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              // Do not register a long-press recognizer for the whole card:
              // it would win the gesture arena over attachments and text.
              // Copy all remains on the card icon and desktop right-click.
              child: Column(
                children: [
                  Container(
                    height: 48,
                    alignment: Alignment.centerLeft,
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    decoration: skinDialogHeaderDecoration(context),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            currentItem.title,
                            key: const Key('cardPreviewTitle'),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontSize: 18),
                          ),
                        ),
                        const SizedBox(width: 10),
                        Text(
                          formatCardModifiedAt(currentItem.modifiedAt),
                          key: const Key('cardPreviewModifiedAt'),
                          maxLines: 1,
                          style: const TextStyle(fontSize: 13),
                        ),
                      ],
                    ),
                  ),
                  Expanded(
                    child: DecoratedBox(
                      key: const Key('cardPreviewBackground'),
                      decoration: cardSurfaceDecoration(
                        color: skinCardSurface(context, color),
                        backgroundImage: backgroundImage,
                        darkVeil: WalletSkinTokens.of(context).isDark,
                      ),
                      child: SingleChildScrollView(
                        padding: EdgeInsets.fromLTRB(
                          14,
                          14,
                          14,
                          18 + MediaQuery.viewInsetsOf(context).bottom,
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Center(
                              child: GestureDetector(
                                behavior: HitTestBehavior.opaque,
                                onLongPressStart: (details) => showCopyAllMenu(
                                  details.globalPosition,
                                ),
                                child: Container(
                                  key: const Key('cardPreviewIcon'),
                                  width: 88,
                                  height: 88,
                                  alignment: Alignment.center,
                                  decoration: BoxDecoration(
                                    color: skinFrameFill(context),
                                    border: skinFrameBorder(context),
                                    borderRadius: BorderRadius.circular(
                                        skinFrameRadius(context, 5)),
                                    boxShadow: skinFrameShadow(context),
                                  ),
                                  child: templateIconWidget(
                                    itemIconId(currentItem, widget.template),
                                    size:
                                        88 * WorkspaceGeometry.framedIconScale,
                                    color: WalletSkinTokens.of(context).isRetro
                                        ? pictogramColorForBackground(color.bg)
                                        : skinTileForPalette(
                                            WalletSkinTokens.of(context),
                                            color,
                                          ).icon,
                                    scaleOriginalToFit: true,
                                  ),
                                ),
                              ),
                            ),
                            const SizedBox(height: 16),
                            for (final field in orderedVisibleFields)
                              Padding(
                                padding: const EdgeInsets.only(bottom: 10),
                                child: TextFormField(
                                  key: ValueKey('cardPreviewField-${field.id}'),
                                  initialValue:
                                      currentItem.values[field.id] ?? '',
                                  readOnly: true,
                                  contextMenuBuilder:
                                      desktopCardTextContextMenu,
                                  obscureText: fieldDefinitionIsSecret(field) &&
                                      !revealedFields.contains(field.id),
                                  minLines:
                                      field.type == 'multiline_note' ? 3 : 1,
                                  maxLines:
                                      field.type == 'multiline_note' ? null : 1,
                                  decoration: InputDecoration(
                                    labelText: field.label,
                                    border: const OutlineInputBorder(),
                                    filled: true,
                                    fillColor:
                                        skinCardFieldFill(context, color),
                                    isDense: true,
                                    contentPadding: const EdgeInsets.symmetric(
                                      horizontal: 12,
                                      vertical: 8,
                                    ),
                                    suffixIconConstraints:
                                        BoxConstraints.tightFor(
                                      width: 36.0 *
                                          (1 +
                                              (fieldDefinitionIsSecret(field)
                                                  ? 1
                                                  : 0) +
                                              (cardFieldLinkFor(
                                                        field,
                                                        currentItem
                                                            .values[field.id],
                                                      ) !=
                                                      null
                                                  ? 1
                                                  : 0)),
                                      height: 40,
                                    ),
                                    suffixIcon: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        if (fieldDefinitionIsSecret(field))
                                          SizedBox(
                                            width: 36,
                                            child: IconButton(
                                              padding: EdgeInsets.zero,
                                              tooltip: revealedFields
                                                      .contains(field.id)
                                                  ? 'Скрыть'
                                                  : 'Показать',
                                              icon: Icon(
                                                revealedFields
                                                        .contains(field.id)
                                                    ? Icons.visibility_off
                                                    : Icons.visibility,
                                                size: 19,
                                              ),
                                              onPressed: () => setState(() {
                                                revealedFields
                                                        .contains(field.id)
                                                    ? revealedFields
                                                        .remove(field.id)
                                                    : revealedFields
                                                        .add(field.id);
                                              }),
                                            ),
                                          ),
                                        if (cardFieldLinkFor(
                                          field,
                                          currentItem.values[field.id],
                                        )
                                            case final link?)
                                          cardFieldLinkButton(
                                            context,
                                            field,
                                            link,
                                          ),
                                        SizedBox(
                                          width: 36,
                                          child: IconButton(
                                            key: ValueKey(
                                                'cardPreviewCopy-${field.id}'),
                                            padding: EdgeInsets.zero,
                                            tooltip: 'Копировать',
                                            icon: Icon(
                                              Icons.copy_outlined,
                                              size: 17,
                                              color: WalletSkinTokens.of(
                                                          context)
                                                      .isRetro
                                                  ? const Color(0xff777777)
                                                  : WalletSkinTokens.of(context)
                                                      .onSurfaceVariant,
                                            ),
                                            onPressed: () => copyCardFieldValue(
                                              currentItem.values[field.id] ??
                                                  '',
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                            if (availableAttachments.any(
                              (attachment) => !attachmentHasInlinePreview(
                                attachment.fileName,
                              ),
                            )) ...[
                              previewAttachmentNames(),
                              const SizedBox(height: 8),
                            ],
                            for (final attachment in availableAttachments.where(
                              (attachment) => attachmentHasInlinePreview(
                                attachment.fileName,
                              ),
                            ))
                              inlineAttachmentPreview(
                                attachment,
                                skinCardFieldFill(context, color),
                              ),
                          ],
                        ),
                      ),
                    ),
                  ),
                  Container(
                    padding: const EdgeInsets.fromLTRB(10, 7, 10, 7),
                    decoration: skinDialogFooterDecoration(context),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        Row(
                          children: [
                            if (availableAttachments.isNotEmpty)
                              SpbGradientActionButton(
                                key: const Key(
                                    'cardPreviewSaveAttachmentButton'),
                                icon: Icons.folder_outlined,
                                tooltip: 'Сохранить вложение',
                                tooltipPreferBelow: defaultTargetPlatform !=
                                    TargetPlatform.android,
                                colors: const [
                                  Color(0xff555555),
                                  Color(0xff050505),
                                ],
                                onTap: chooseAttachmentToSave,
                              ),
                            const Spacer(),
                            SpbGradientActionButton(
                              key: const Key('cardPreviewEditButton'),
                              icon: Icons.edit,
                              tooltip: 'Редактировать карточку',
                              tooltipPreferBelow: defaultTargetPlatform !=
                                  TargetPlatform.android,
                              colors: const [
                                Color(0xff5bc96d),
                                Color(0xff08772f),
                              ],
                              onTap: () => Navigator.pop(
                                  context, CardPreviewAction.edit),
                            ),
                            const SizedBox(width: 6),
                            SpbGradientActionButton(
                              key: const Key('cardPreviewDeleteButton'),
                              icon: Icons.delete_outline,
                              tooltip: 'Удалить карточку',
                              tooltipPreferBelow: defaultTargetPlatform !=
                                  TargetPlatform.android,
                              colors: const [
                                Color(0xffffdc58),
                                Color(0xffc58a00),
                              ],
                              onTap: () => Navigator.pop(
                                context,
                                CardPreviewAction.delete,
                              ),
                            ),
                            const SizedBox(width: 6),
                            SpbGradientActionButton(
                              key: const Key('cardPreviewBackButton'),
                              icon: Icons.close,
                              tooltip: 'Выйти из просмотра',
                              tooltipPreferBelow: defaultTargetPlatform !=
                                  TargetPlatform.android,
                              colors: const [
                                Color(0xffff5a5f),
                                Color(0xffa90000),
                              ],
                              onTap: () => Navigator.pop(
                                  context, CardPreviewAction.back),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class SpbGradientActionButton extends StatelessWidget {
  const SpbGradientActionButton({
    required this.icon,
    required this.tooltip,
    required this.colors,
    required this.onTap,
    this.tooltipPreferBelow = true,
    this.hoverHighlight = false,
    super.key,
  });

  final IconData icon;
  final String tooltip;
  final List<Color> colors;
  final VoidCallback? onTap;
  final bool tooltipPreferBelow;
  final bool hoverHighlight;

  @override
  Widget build(BuildContext context) {
    if (!WalletSkinTokens.of(context).isRetro) {
      return skinModernActionButton(
        context: context,
        icon: icon,
        tooltip: tooltip,
        colors: colors,
        onTap: onTap,
        tooltipPreferBelow: tooltipPreferBelow,
      );
    }
    return SizedBox.square(
      dimension: 48,
      child: Center(
        child: Tooltip(
          message: tooltip,
          preferBelow: tooltipPreferBelow,
          child: Opacity(
            opacity: onTap == null ? 0.55 : 1,
            child: Material(
              color: Colors.transparent,
              child: InkWell(
                onTap: onTap,
                hoverColor: hoverHighlight ? const Color(0x40ffffff) : null,
                focusColor: hoverHighlight ? const Color(0x60ffffff) : null,
                highlightColor: hoverHighlight ? const Color(0x40ffffff) : null,
                child: Ink(
                  width: 38,
                  height: 34,
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: colors,
                    ),
                    border: Border.all(color: const Color(0xff56636c)),
                    borderRadius: BorderRadius.circular(3),
                  ),
                  child: Icon(icon, color: Colors.white, size: 22),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class CardEditorSnapshot {
  const CardEditorSnapshot({
    required this.templateId,
    required this.colorId,
    required this.categorySelection,
    required this.iconId,
    required this.title,
    required this.category,
    required this.values,
    required this.fieldOrder,
    required this.hiddenFieldIds,
    required this.attachments,
    this.backgroundImageBase64,
    this.spbColor,
    this.customFields = const [],
  });

  final String templateId;
  final String colorId;
  final String categorySelection;
  final String iconId;
  final String title;
  final String category;
  final Map<String, String> values;
  final List<String> fieldOrder;
  final Set<String> hiddenFieldIds;
  final List<SecretAttachment> attachments;
  final String? backgroundImageBase64;
  final int? spbColor;
  final List<FieldDefinition> customFields;

  String get signature => [
        templateId,
        colorId,
        categorySelection,
        iconId,
        title,
        category,
        backgroundImageBase64 ?? '',
        spbColor?.toString() ?? '',
        fieldOrder.join('\u0001'),
        (hiddenFieldIds.toList()..sort()).join('\u0001'),
        for (final entry in values.entries) '${entry.key}\u0001${entry.value}',
        jsonEncode(customFields.map((field) => field.toJson()).toList()),
        for (final entry in attachments)
          '${entry.id}\u0001${entry.fileName}\u0001${entry.size}\u0001${entry.deleted}',
      ].join('\u0002');
}

class ItemEditorDialog extends StatefulWidget {
  const ItemEditorDialog({
    required this.templates,
    required this.categories,
    this.categoryIcons = const {},
    this.initial,
    this.initialTemplateId,
    this.initialCategory,
    this.supportsAttachments = false,
    this.loadAttachmentBytes,
    super.key,
  });

  final List<CardTemplate> templates;
  final List<String> categories;
  final Map<String, String> categoryIcons;
  final SecretItem? initial;
  final String? initialTemplateId;
  final String? initialCategory;
  final bool supportsAttachments;
  final Future<List<int>> Function(String attachmentId)? loadAttachmentBytes;

  @override
  State<ItemEditorDialog> createState() => _ItemEditorDialogState();
}

class _ItemEditorDialogState extends State<ItemEditorDialog> {
  static const emptyCategoryValue = '__empty_category__';
  static const newCategoryValue = '__new_category__';

  late String templateId;
  late String colorId;
  late String categorySelection;
  late String iconId;
  late final DateTime editorOpenedAt;
  late final TextEditingController title;
  late final TextEditingController category;
  late final Map<String, TextEditingController> values;
  late List<String> fieldOrder;
  late Set<String> hiddenFieldIds;
  late List<SecretAttachment> attachments;
  String? backgroundImageBase64;
  int? spbColor;
  final Set<String> visibleSecrets = {};
  final List<FieldDefinition> customFields = [];
  final List<CardEditorSnapshot> undoHistory = [];
  final ScrollController editorScrollController = ScrollController();
  bool attachmentDropActive = false;
  Offset? lastAttachmentPressPosition;
  Timer? backgroundLongPressTimer;
  int? backgroundLongPressPointer;
  Offset? backgroundLongPressOrigin;

  Color get retroEditorBackgroundColor => spbColor == null
      ? colorById(colorId).bg
      : Color(0xff000000 | (spbColor! & 0x00ffffff));

  SkinTilePair get skinEditorTile {
    final t = WalletSkinTokens.of(context);
    return spbColor == null
        ? skinTileForPalette(t, colorById(colorId))
        : t.customTile(retroEditorBackgroundColor);
  }

  /// Surface colour of the editor; Retro keeps the stored card colour, Dark
  /// uses the main theme colour (see skinCardSurface).
  Color get editorBackgroundColor => WalletSkinTokens.of(context).isRetro
      ? retroEditorBackgroundColor
      : skinIsDark(context)
          ? WalletSkinTokens.of(context).bg
          : skinCardWindowBackground(context, skinEditorTile.tile);

  /// Field fill on the editor surface.
  // Dark fields show the editor surface (see skinCardFieldsTheme).
  Color get editorFieldFill => WalletSkinTokens.of(context).isRetro
      ? retroEditorBackgroundColor
      : skinIsDark(context)
          ? Colors.transparent
          : WalletSkinTokens.of(context).surface.withValues(alpha: 0.92);

  /// Colour of single-colour pictograms on the editor surface.
  Color get editorPictogramColor => WalletSkinTokens.of(context).isRetro
      ? pictogramColorForBackground(retroEditorBackgroundColor)
      : skinEditorTile.icon;

  ImageProvider? get editorBackgroundImage {
    final encoded = backgroundImageBase64;
    if (encoded == null || encoded.isEmpty) return null;
    try {
      return MemoryImage(base64Decode(encoded));
    } catch (_) {
      return null;
    }
  }

  CardTemplate get template =>
      widget.templates.firstWhere((entry) => entry.id == templateId);

  List<FieldDefinition> get allCardFields {
    final result = <FieldDefinition>[...template.fields, ...customFields];
    final known = result.map((field) => field.id).toSet();
    for (final entry in widget.initial?.values.entries ??
        const <MapEntry<String, String>>[]) {
      final id = entry.key;
      if (!cardFieldValueIsPopulated(entry.value)) continue;
      if (known.add(id)) {
        result.add(
          FieldDefinition(
            id: id,
            label:
                'Сохранённое поле ${id.length > 8 ? id.substring(0, 8) : id}',
            type: 'text',
          ),
        );
      }
    }
    return result;
  }

  @override
  void initState() {
    super.initState();
    editorOpenedAt = DateTime.now();
    customFields.addAll(widget.initial?.customFields ?? const []);
    templateId = preferredNewCardTemplateId(
      widget.templates,
      widget.initial?.templateId ?? widget.initialTemplateId,
    )!;
    colorId = widget.initial?.colorId ?? template.colorId;
    iconId = widget.initial?.iconId ?? template.iconId;
    title = TextEditingController(text: widget.initial?.title ?? '');
    final initialCategory =
        widget.initial?.category.trim() ?? widget.initialCategory?.trim() ?? '';
    category = TextEditingController(text: initialCategory);
    categorySelection = initialCategory.isEmpty
        ? emptyCategoryValue
        : widget.categories.contains(initialCategory)
            ? initialCategory
            : newCategoryValue;
    values = {
      for (final field in allCardFields)
        field.id: TextEditingController(
          text: initialCardFieldText(
            field,
            widget.initial?.values[field.id] ?? '',
          ),
        ),
    };
    hiddenFieldIds = {...?widget.initial?.hiddenFieldIds};
    final availableIds = allCardFields.map((field) => field.id).toSet();
    fieldOrder = [
      for (final id in widget.initial?.fieldOrder ?? const <String>[])
        if (availableIds.contains(id) && !hiddenFieldIds.contains(id)) id,
      for (final field in allCardFields)
        if (!(widget.initial?.fieldOrder.contains(field.id) ?? false) &&
            !hiddenFieldIds.contains(field.id))
          field.id,
    ];
    attachments = [...?widget.initial?.attachments];
    backgroundImageBase64 = widget.initial?.backgroundImageBase64;
    spbColor = widget.initial?.spbColor;
  }

  @override
  void dispose() {
    backgroundLongPressTimer?.cancel();
    title.dispose();
    category.dispose();
    for (final controller in values.values) {
      controller.dispose();
    }
    editorScrollController.dispose();
    super.dispose();
  }

  CardEditorSnapshot currentSnapshot() => CardEditorSnapshot(
        templateId: templateId,
        colorId: colorId,
        categorySelection: categorySelection,
        iconId: iconId,
        title: title.text,
        category: category.text,
        values: {
          for (final entry in values.entries) entry.key: entry.value.text
        },
        fieldOrder: [...fieldOrder],
        hiddenFieldIds: {...hiddenFieldIds},
        customFields: [...customFields],
        attachments: [...attachments],
        backgroundImageBase64: backgroundImageBase64,
        spbColor: spbColor,
      );

  void rememberCurrentAction() {
    final snapshot = currentSnapshot();
    if (undoHistory.isNotEmpty &&
        undoHistory.last.signature == snapshot.signature) {
      return;
    }
    setState(() {
      undoHistory.add(snapshot);
      if (undoHistory.length > 100) undoHistory.removeAt(0);
    });
  }

  void undoLastAction() {
    if (undoHistory.isEmpty) return;
    final snapshot = undoHistory.removeLast();
    setState(() {
      templateId = snapshot.templateId;
      customFields
        ..clear()
        ..addAll(snapshot.customFields);
      colorId = snapshot.colorId;
      categorySelection = snapshot.categorySelection;
      iconId = snapshot.iconId;
      title.text = snapshot.title;
      category.text = snapshot.category;
      for (final entry in values.entries) {
        entry.value.text = snapshot.values[entry.key] ?? '';
      }
      for (final entry in snapshot.values.entries) {
        values.putIfAbsent(
          entry.key,
          () => TextEditingController(text: entry.value),
        );
      }
      fieldOrder = [...snapshot.fieldOrder];
      hiddenFieldIds = {...snapshot.hiddenFieldIds};
      attachments = [...snapshot.attachments];
      backgroundImageBase64 = snapshot.backgroundImageBase64;
      spbColor = snapshot.spbColor;
    });
  }

  Widget cardIconPickers({
    bool singleRow = false,
    bool compactButtons = false,
    double buttonHeight = 48,
  }) =>
      Align(
          alignment: Alignment.bottomCenter,
          child: ColorPicker(
              value: colorId,
              label: 'Выбор цвета карточки',
              showLabel: false,
              stretch: true,
              onChanged: changeCardColor));

  Future<void> pickSpbCardIcon() async {
    final picked = await showSpbOriginalIconPickerDialog(
      context,
      iconId,
      fullScreenOnNarrow: true,
    );
    if (picked == null || !mounted) return;
    rememberCurrentAction();
    setState(() => iconId = picked);
  }

  Future<void> pickCardPictogram() async {
    final picked = await showIconPickerDialog(
      context,
      iconId,
      fullScreenOnNarrow: true,
    );
    if (picked == null || !mounted) return;
    rememberCurrentAction();
    setState(() => iconId = picked);
  }

  Future<void> pickCardThirdPartyIcon() async {
    final picked = await showThirdPartyIconPickerDialog(
      context,
      fullScreenOnNarrow: true,
      hideSearch: true,
    );
    if (picked == null || !mounted) return;
    final bytes = thirdPartyIconPngs[picked];
    if (bytes == null) return;
    rememberCurrentAction();
    setState(() => iconId = registerEmbeddedIcon(bytes));
  }

  Future<void> pickCardBrandIcon() async {
    final picked = await showBrandIconPickerDialog(
      context,
      fullScreenOnNarrow: true,
    );
    if (picked == null || !mounted) return;
    final bytes = brandIconPngs[picked];
    if (bytes == null) return;
    rememberCurrentAction();
    setState(() => iconId = registerEmbeddedIcon(bytes));
  }

  Future<void> pickCardCustomIconFile() async {
    final picked = await pickUserIconFile(context);
    if (picked == null || !mounted) return;
    await applyImportedCardIcon(picked.bytes, picked.fileName);
  }

  Future<void> applyImportedCardIcon(
    Uint8List pngBytes,
    String fileName,
  ) async {
    final registration = await registerUserThirdPartyIconWithFeedback(
      context,
      pngBytes,
      fileName,
    );
    if (registration == null || !mounted) return;
    rememberCurrentAction();
    setState(() => iconId = registerEmbeddedIcon(registration.bytes));
  }

  @override
  Widget build(BuildContext context) {
    final mediaQuery = MediaQuery.of(context);
    final media = mediaQuery.size;
    final keyboardInset = mediaQuery.viewInsets.bottom;
    final availableHeight = max(0.0, media.height - keyboardInset);
    final fullScreen = Platform.isAndroid || media.width < 700;
    return AnimatedPadding(
      duration: const Duration(milliseconds: 180),
      curve: Curves.easeOut,
      padding: EdgeInsets.only(bottom: keyboardInset),
      child: Align(
        alignment: Alignment.center,
        child: Material(
          color: skinDialogBackground(context),
          elevation: 24,
          clipBehavior: Clip.antiAlias,
          shape: skinDialogShape(context),
          child: SizedBox(
            key: const Key('cardEditorSurface'),
            width: fullScreen ? media.width : min(media.width - 24, 720),
            height: fullScreen
                ? availableHeight
                : min(max(0.0, availableHeight - 24), 760),
            child: Column(
              children: [
                Container(
                  height: 48,
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  decoration: skinDialogHeaderDecoration(context),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          title.text.trim().isEmpty
                              ? (widget.initial == null
                                  ? 'Новая карточка'
                                  : 'Редактировать карточку')
                              : title.text,
                          key: const Key('cardWindowTitle'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 18),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Text(
                        formatCardModifiedAt(
                          widget.initial?.modifiedAt ?? editorOpenedAt,
                        ),
                        key: const Key('cardEditorModifiedAt'),
                        maxLines: 1,
                        style: const TextStyle(fontSize: 13),
                      ),
                    ],
                  ),
                ),
                Expanded(
                  child: DecoratedBox(
                    key: const Key('cardEditorBackground'),
                    decoration: cardSurfaceDecoration(
                      color: editorBackgroundColor,
                      backgroundImage: editorBackgroundImage,
                    ),
                    child: Listener(
                      behavior: HitTestBehavior.translucent,
                      onPointerDown: handleEditorSurfacePointerDown,
                      onPointerMove: handleEditorSurfacePointerMove,
                      onPointerUp: handleEditorSurfacePointerEnd,
                      onPointerCancel: handleEditorSurfacePointerEnd,
                      child: Scrollbar(
                        controller: editorScrollController,
                        thumbVisibility: true,
                        interactive: true,
                        child: SingleChildScrollView(
                          controller: editorScrollController,
                          padding: const EdgeInsets.fromLTRB(14, 14, 14, 18),
                          child:
                              buildCardEditorContent(wideLayout: !fullScreen),
                        ),
                      ),
                    ),
                  ),
                ),
                Container(
                  height: 64,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 7,
                  ),
                  decoration: skinDialogFooterDecoration(context),
                  child: Row(
                    children: [
                      if (widget.supportsAttachments) ...[
                        if (activeAttachments.isNotEmpty) ...[
                          SpbGradientActionButton(
                            key: const Key('cardEditorSaveAttachmentButton'),
                            icon: Icons.folder_outlined,
                            tooltip: 'Сохранить вложение',
                            tooltipPreferBelow:
                                defaultTargetPlatform != TargetPlatform.android,
                            colors: const [
                              Color(0xff555555),
                              Color(0xff050505),
                            ],
                            onTap: chooseAttachmentToExport,
                          ),
                          const SizedBox(width: 6),
                        ],
                        buildAddAttachmentButton(),
                        if (activeAttachments.isNotEmpty) ...[
                          const SizedBox(width: 6),
                          SpbGradientActionButton(
                            key: const Key('cardEditorDeleteAttachmentButton'),
                            icon: Icons.delete,
                            tooltip: 'Удалить вложение',
                            tooltipPreferBelow:
                                defaultTargetPlatform != TargetPlatform.android,
                            colors: const [
                              Color(0xffff5a5f),
                              Color(0xffa90000),
                            ],
                            onTap: chooseAttachmentToDelete,
                          ),
                        ],
                      ],
                      const Spacer(),
                      SpbGradientActionButton(
                        key: const Key('cardUndoButton'),
                        icon: Icons.undo,
                        tooltip: 'Отменить последнее действие',
                        tooltipPreferBelow:
                            defaultTargetPlatform != TargetPlatform.android,
                        colors: const [Color(0xffffdc58), Color(0xffc58a00)],
                        onTap: undoHistory.isEmpty ? null : undoLastAction,
                      ),
                      const SizedBox(width: 6),
                      ValueListenableBuilder<TextEditingValue>(
                        valueListenable: title,
                        builder: (context, value, child) {
                          if (widget.initial == null &&
                              value.text.trim().isEmpty) {
                            return const SizedBox.shrink();
                          }
                          return child!;
                        },
                        child: Padding(
                          padding: const EdgeInsets.only(right: 6),
                          child: SpbGradientActionButton(
                            key: const Key('cardSaveButton'),
                            icon: Icons.check,
                            tooltip: 'Сохранить карточку',
                            tooltipPreferBelow:
                                defaultTargetPlatform != TargetPlatform.android,
                            colors: const [
                              Color(0xff5bc96d),
                              Color(0xff08772f),
                            ],
                            onTap: saveCard,
                          ),
                        ),
                      ),
                      SpbGradientActionButton(
                        key: const Key('cardCloseButton'),
                        icon: Icons.close,
                        tooltip: 'Закрыть без сохранения',
                        tooltipPreferBelow:
                            defaultTargetPlatform != TargetPlatform.android,
                        colors: const [Color(0xffff5a5f), Color(0xffa90000)],
                        onTap: () => Navigator.pop(context),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Future<void> addCustomField() async {
    final label = TextEditingController();
    var type = 'text';
    final field = await showDialog<FieldDefinition>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, update) => AlertDialog(
          title: const Text('Добавить поле'),
          content: SizedBox(
            width: 360,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  key: const Key('cardNewFieldName'),
                  controller: label,
                  autofocus: true,
                  onChanged: (_) => update(() {}),
                  decoration: const InputDecoration(labelText: 'Название поля'),
                ),
                const SizedBox(height: 16),
                DropdownButtonFormField<String>(
                  key: const Key('cardNewFieldType'),
                  initialValue: type,
                  isExpanded: true,
                  decoration:
                      const InputDecoration(labelText: 'Тип переменной'),
                  items: const [
                    DropdownMenuItem(
                        value: 'text', child: Text('Маленькая строка')),
                    DropdownMenuItem(value: 'username', child: Text('Логин')),
                    DropdownMenuItem(
                        value: 'multiline_note', child: Text('Большая строка')),
                    DropdownMenuItem(value: 'password', child: Text('Пароль')),
                    DropdownMenuItem(
                        value: 'custom_secret', child: Text('Секрет')),
                    DropdownMenuItem(value: 'number', child: Text('Число')),
                    DropdownMenuItem(value: 'email', child: Text('Email')),
                    DropdownMenuItem(value: 'phone', child: Text('Телефон')),
                    DropdownMenuItem(value: 'date', child: Text('Дата')),
                    DropdownMenuItem(value: 'url', child: Text('WEB')),
                  ],
                  onChanged: (value) => update(() => type = value ?? 'text'),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text('Отмена'),
            ),
            TextButton(
              key: const Key('cardNewFieldConfirm'),
              onPressed: label.text.trim().isEmpty
                  ? null
                  : () => Navigator.pop(
                        dialogContext,
                        FieldDefinition(
                          id: SpbWalletDatabase.makeId(),
                          label: label.text.trim(),
                          type: type,
                          secret: fieldTypeIsSecret(type),
                        ),
                      ),
              child: const Text('Добавить'),
            ),
          ],
        ),
      ),
    );
    // The dialog route may still animate after its result is delivered.
    // Dispose only after its text field has left the widget tree.
    await Future<void>.delayed(kThemeAnimationDuration);
    label.dispose();
    if (field == null || !mounted) return;
    rememberCurrentAction();
    setState(() {
      customFields.add(field);
      values[field.id] = TextEditingController(
        text: initialCardFieldText(field, ''),
      );
      fieldOrder.add(field.id);
    });
  }

  Widget buildCardEditorContent({required bool wideLayout}) {
    return LayoutBuilder(
        builder: (context, constraints) => Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (wideLayout && constraints.maxWidth >= 600)
                  ...buildWideCardEditorHeader()
                else
                  ...buildNarrowCardEditorHeader(),
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton.icon(
                    key: const Key('cardAddFieldButton'),
                    onPressed: addCustomField,
                    icon: const Icon(Icons.add),
                    label: const Text('Добавить поле'),
                  ),
                ),
                const SizedBox(height: 10),
                for (final field in orderedCardFields)
                  EnsureVisibleWhenFocused(
                    child: Padding(
                      padding: const EdgeInsets.only(bottom: 10),
                      child: buildCardValueField(field),
                    ),
                  ),
                if (widget.supportsAttachments) buildCardAttachmentsEditor(),
              ],
            ));
  }

  List<Widget> buildWideCardEditorHeader() {
    return [
      SizedBox(
        height: 100,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SizedBox(
              width: 112,
              child: Align(
                alignment: Alignment.topLeft,
                child: cardBoundIcon(dimension: 100, iconSize: 70),
              ),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  cardTitleEditor(boldValue: true),
                  const Spacer(),
                  cardIconPickers(singleRow: true),
                ],
              ),
            ),
          ],
        ),
      ),
      const SizedBox(height: 7),
      const SizedBox(height: 10),
      SizedBox(
        height: 45,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            editorSelectionIcon(
              key: const Key('cardTemplatePreviewIcon'),
              contentKey: const Key('cardTemplatePreviewContent'),
              iconId: template.iconId,
            ),
            const SizedBox(width: 5),
            Expanded(
              child: cardTemplateEditor(
                includeMenuIcons: true,
                includeSelectedIcon: false,
              ),
            ),
            const SizedBox(width: 5),
            Expanded(child: categoryDropdown(includeMenuIcons: true)),
            const SizedBox(width: 5),
            editorSelectionIcon(
              key: const Key('cardCategoryPreviewIcon'),
              contentKey: const Key('cardCategoryPreviewContent'),
              iconId: selectedCategoryIconId,
            ),
          ],
        ),
      ),
      if (selectedCategoryValue == newCategoryValue) ...[
        const SizedBox(height: 10),
        newCategoryEditor(),
      ],
    ];
  }

  List<Widget> buildNarrowCardEditorHeader() {
    return [
      Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          cardBoundIcon(
            dimension: 88,
            iconSize: 80,
            scaleOriginalToFit: true,
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                cardTitleEditor(boldValue: true, adaptiveHeight: true),
                const SizedBox(height: 16),
                cardIconPickers(
                  singleRow: true,
                  compactButtons: true,
                  buttonHeight: 88,
                ),
              ],
            ),
          ),
        ],
      ),
      const SizedBox(height: 10),
      const SizedBox(height: 10),
      narrowEditorSelectionRow(
        previewKey: const Key('cardTemplatePreviewIcon'),
        contentKey: const Key('cardTemplatePreviewContent'),
        iconId: template.iconId,
        field: cardTemplateEditor(
          includeMenuIcons: true,
          includeSelectedIcon: false,
        ),
      ),
      const SizedBox(height: 9),
      narrowEditorSelectionRow(
        previewKey: const Key('cardCategoryPreviewIcon'),
        contentKey: const Key('cardCategoryPreviewContent'),
        iconId: selectedCategoryIconId,
        field: categoryDropdown(includeMenuIcons: true),
      ),
      if (selectedCategoryValue == newCategoryValue) ...[
        const SizedBox(height: 10),
        newCategoryEditor(),
      ],
    ];
  }

  Widget narrowEditorSelectionRow({
    required Key previewKey,
    required Key contentKey,
    required String iconId,
    required Widget field,
  }) {
    return SizedBox(
      height: 45,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          editorSelectionIcon(
            key: previewKey,
            contentKey: contentKey,
            iconId: iconId,
          ),
          const SizedBox(width: 5),
          Expanded(child: field),
        ],
      ),
    );
  }

  Widget cardBoundIcon({
    double dimension = 112,
    double iconSize = 88,
    bool scaleOriginalToFit = false,
  }) {
    return IconEditorTarget(
      onSelected: (value) {
        rememberCurrentAction();
        setState(() => iconId = value);
      },
      onImage: applyImportedCardIcon,
      child: Container(
        key: const Key('cardBoundIcon'),
        width: dimension,
        height: dimension,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: skinFrameFill(context),
          border: skinFrameBorder(context),
          borderRadius: BorderRadius.circular(skinFrameRadius(context, 5)),
          boxShadow: skinFrameShadow(context),
        ),
        child: templateIconWidget(
          iconId,
          size: iconSize,
          color: editorPictogramColor,
          scaleOriginalToFit: scaleOriginalToFit,
        ),
      ),
    );
  }

  Widget cardTitleEditor({
    bool boldValue = false,
    bool adaptiveHeight = false,
  }) {
    final field = TextField(
      key: const Key('cardTitleField'),
      controller: title,
      onTap: rememberCurrentAction,
      contextMenuBuilder: desktopCardTextContextMenu,
      onChanged: (_) => setState(() {}),
      minLines: 1,
      maxLines: adaptiveHeight ? null : 1,
      style: TextStyle(
        fontWeight: boldValue ? FontWeight.bold : FontWeight.normal,
      ),
      decoration: const InputDecoration(
        labelText: 'Название карточки',
        border: OutlineInputBorder(),
        isDense: true,
        contentPadding: EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      ),
    );
    return EnsureVisibleWhenFocused(
      child: adaptiveHeight
          ? ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 45),
              child: field,
            )
          : SizedBox(height: 45, child: field),
    );
  }

  Widget cardTemplateEditor({
    required bool includeMenuIcons,
    required bool includeSelectedIcon,
  }) {
    return SizedBox(
      height: 45,
      child: DropdownButtonFormField<String>(
        key: const Key('cardTemplateField'),
        isExpanded: true,
        initialValue: templateId,
        decoration: const InputDecoration(
          labelText: 'Название шаблона',
          border: OutlineInputBorder(),
          isDense: true,
          contentPadding: EdgeInsets.symmetric(horizontal: 12, vertical: 7),
        ),
        items: widget.templates
            .map(
              (entry) => DropdownMenuItem(
                value: entry.id,
                child: includeMenuIcons
                    ? cardTemplateMenuLabel(entry)
                    : Text(
                        entry.displayName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
              ),
            )
            .toList(),
        selectedItemBuilder: includeMenuIcons && !includeSelectedIcon
            ? (context) => [
                  for (final entry in widget.templates)
                    Align(
                      alignment: Alignment.centerLeft,
                      child: Text(
                        entry.displayName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                ]
            : null,
        onChanged: (value) {
          if (value == null || value == templateId) return;
          rememberCurrentAction();
          setState(() {
            templateId = value;
            if (widget.initial == null || widget.initial?.iconId == null) {
              iconId = template.iconId;
            }
            for (final field in template.fields) {
              values.putIfAbsent(
                field.id,
                () => TextEditingController(
                  text: initialCardFieldText(
                    field,
                    widget.initial?.values[field.id] ?? '',
                  ),
                ),
              );
            }
            hiddenFieldIds = {};
            fieldOrder = [for (final field in allCardFields) field.id];
          });
        },
      ),
    );
  }

  void changeCardColor(String value) {
    if (value == colorId) return;
    rememberCurrentAction();
    setState(() {
      colorId = value;
      spbColor = paletteColorToSpb(value);
    });
  }

  Widget editorSelectionIcon({
    required Key key,
    required Key contentKey,
    required String iconId,
  }) {
    return Align(
      alignment: Alignment.topCenter,
      child: Container(
        key: key,
        width: 41,
        height: 41,
        alignment: Alignment.center,
        padding: const EdgeInsets.all(2),
        decoration: BoxDecoration(
          color: skinFrameFill(context),
          border: Border.all(color: skinFrameEdge(context)),
          borderRadius: BorderRadius.circular(4),
        ),
        child: SizedBox(
          key: contentKey,
          width: 33,
          height: 33,
          child: Center(
            child: templateIconWidget(
              iconId,
              size: 33,
              color: editorPictogramColor,
              scaleOriginalToFit: true,
            ),
          ),
        ),
      ),
    );
  }

  String get selectedCategoryIconId {
    final selected = selectedCategoryValue;
    if (selected == emptyCategoryValue || selected == newCategoryValue) {
      return 'folder';
    }
    return widget.categoryIcons[selected] ?? 'folder';
  }

  List<FieldDefinition> get orderedCardFields {
    final ordered = [
      for (final id in fieldOrder)
        for (final field in allCardFields)
          if (field.id == id) field,
    ];
    return [
      ...ordered.where((field) => field.type != 'multiline_note'),
      ...ordered.where((field) => field.type == 'multiline_note'),
    ];
  }

  Widget cardTemplateMenuLabel(CardTemplate entry) {
    Widget icon = templateIconWidget(entry.iconId,
        size: 24,
        color: templatePictogramColor(entry.colorId),
        scaleOriginalToFit: true);
    final encoded = entry.embeddedIconBase64;
    if (encoded != null) {
      try {
        final fallback = icon;
        icon = Image.memory(base64Decode(encoded),
            width: 24,
            height: 24,
            fit: BoxFit.contain,
            errorBuilder: (_, __, ___) => fallback);
      } on FormatException {
        // An invalid optional preview must not prevent choosing the template.
      }
    }
    return ObjectSelectionMenuLabel(
      entry.displayName,
      key: ValueKey('cardTemplateIcon-${entry.id}'),
      image: icon,
    );
  }

  Widget buildCardValueField(FieldDefinition field) {
    final controller = values.putIfAbsent(
      field.id,
      () => TextEditingController(),
    );
    final visible = visibleSecrets.contains(field.id);
    final index = fieldOrder.indexOf(field.id);
    final multiline = field.type == 'multiline_note';
    final textField = TextField(
      key: ValueKey('cardField-${field.id}'),
      controller: controller,
      onTap: rememberCurrentAction,
      contextMenuBuilder: desktopCardTextContextMenu,
      obscureText: fieldDefinitionIsSecret(field) && !visible,
      keyboardType:
          multiline ? TextInputType.multiline : keyboardTypeForField(field),
      textInputAction:
          multiline ? TextInputAction.newline : TextInputAction.next,
      inputFormatters: inputFormattersForField(field),
      minLines: multiline ? null : 1,
      maxLines: multiline ? null : 1,
      expands: multiline,
      scrollPadding: const EdgeInsets.only(bottom: 140),
      decoration: InputDecoration(
        labelText: '${field.label}${field.required ? ' *' : ''}',
        hintText: hintTextForField(field),
        border: const OutlineInputBorder(),
        filled: true,
        fillColor: editorFieldFill,
        isDense: true,
        contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
        suffixIcon: fieldSuffixIcon(field, controller, visible),
      ),
    );

    if (multiline) {
      return SizedBox(height: 180, child: textField);
    }

    return IntrinsicHeight(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(child: SizedBox(height: 45, child: textField)),
          const SizedBox(width: 5),
          SizedBox(
            width: 34,
            child: Column(
              children: [
                fieldOrderButton(
                  key: ValueKey('cardFieldUp-${field.id}'),
                  icon: Icons.keyboard_arrow_up,
                  tooltip: 'Переместить поле вверх',
                  onTap: index > 0 ? () => moveCardField(field.id, -1) : null,
                  expanded: true,
                ),
                const SizedBox(height: 3),
                fieldOrderButton(
                  key: ValueKey('cardFieldDown-${field.id}'),
                  icon: Icons.keyboard_arrow_down,
                  tooltip: 'Переместить поле вниз',
                  onTap: index >= 0 && index < fieldOrder.length - 1
                      ? () => moveCardField(field.id, 1)
                      : null,
                  expanded: true,
                ),
              ],
            ),
          ),
          const SizedBox(width: 5),
          SizedBox(
            width: 38,
            child: fieldOrderButton(
              key: ValueKey('cardFieldDelete-${field.id}'),
              icon: Icons.delete_outline,
              tooltip: 'Удалить поле из списка',
              onTap: () => removeCardField(field.id),
            ),
          ),
        ],
      ),
    );
  }

  Widget fieldOrderButton({
    required Key key,
    required IconData icon,
    required String tooltip,
    required VoidCallback? onTap,
    bool expanded = false,
  }) {
    final button = Tooltip(
      message: tooltip,
      child: Opacity(
        opacity: onTap == null ? 0.45 : 1,
        child: Material(
          key: key,
          color: Colors.transparent,
          child: InkWell(
            onTap: onTap,
            child: Ink(
              decoration: BoxDecoration(
                gradient: skinGrayGradient(context, const Color(0xff969696)),
                border: Border.all(color: skinGrayBorder(context)),
                borderRadius: BorderRadius.circular(3),
              ),
              child: Center(
                child: Icon(icon, size: 19, color: skinGrayForeground(context)),
              ),
            ),
          ),
        ),
      ),
    );
    return expanded ? Expanded(child: button) : button;
  }

  void moveCardField(String fieldId, int offset) {
    final oldIndex = fieldOrder.indexOf(fieldId);
    final newIndex = oldIndex + offset;
    if (oldIndex < 0 || newIndex < 0 || newIndex >= fieldOrder.length) return;
    rememberCurrentAction();
    setState(() {
      fieldOrder.removeAt(oldIndex);
      fieldOrder.insert(newIndex, fieldId);
    });
  }

  void removeCardField(String fieldId) {
    if (!fieldOrder.contains(fieldId)) return;
    rememberCurrentAction();
    setState(() {
      fieldOrder.remove(fieldId);
      hiddenFieldIds.add(fieldId);
    });
  }

  Widget buildCardAttachmentsEditor() {
    final active = activeAttachments;
    if (active.isEmpty) return const SizedBox.shrink();
    final files = active.where(
      (attachment) => !attachmentHasInlinePreview(attachment.fileName),
    );
    final inlineAttachments = active.where(
      (attachment) => attachmentHasInlinePreview(attachment.fileName),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final attachment in files)
          Material(
            key: ValueKey('cardEditorAttachment-${attachment.fileName}'),
            color: Colors.transparent,
            child: InkWell(
              onTapDown: (details) =>
                  lastAttachmentPressPosition = details.globalPosition,
              onTap: () => previewEditorAttachment(attachment),
              onLongPress: () => handleEditorAttachmentLongPress(attachment),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 7),
                child: Row(
                  children: [
                    const Icon(Icons.attach_file, size: 19),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        attachment.fileName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          decoration: TextDecoration.underline,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        for (final attachment in inlineAttachments)
          editorInlineAttachment(attachment),
      ],
    );
  }

  Widget editorInlineAttachment(SecretAttachment attachment) {
    return FutureBuilder<Uint8List>(
      future: editorAttachmentBytes(attachment),
      builder: (context, snapshot) {
        final bytes = snapshot.data;
        final isText = attachmentIsCopyableText(attachment.fileName);
        Widget content;
        if (bytes == null) {
          content = const SizedBox(
            height: 72,
            child: Center(child: CircularProgressIndicator()),
          );
        } else if (attachmentIsPdf(attachment.fileName)) {
          content = InlinePdfAttachmentPreview(bytes: bytes);
        } else if (isText) {
          content = selectableTextAttachmentPreview(
            attachment.fileName,
            bytes,
            key: ValueKey(
              'cardEditorInlineText-${attachment.fileName}',
            ),
          );
        } else {
          content = ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 320),
            child: Image.memory(
              bytes,
              width: double.infinity,
              fit: BoxFit.contain,
              errorBuilder: (_, __, ___) => const SizedBox(
                height: 72,
                child: Center(
                  child: Icon(Icons.broken_image_outlined),
                ),
              ),
            ),
          );
        }
        final header = Padding(
          padding: const EdgeInsets.all(8),
          child: Text(
            attachment.fileName,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              fontWeight: FontWeight.w600,
              decoration: TextDecoration.underline,
            ),
          ),
        );
        return Padding(
          key: ValueKey('cardEditorInlineAttachment-${attachment.fileName}'),
          padding: const EdgeInsets.only(top: 10),
          child: Material(
            color: WalletSkinTokens.of(context).isRetro
                ? editorBackgroundColor.withValues(alpha: 0.9)
                : WalletSkinTokens.of(context).surface,
            shape: RoundedRectangleBorder(
              side: const BorderSide(color: Color(0xff82929d)),
              borderRadius: BorderRadius.circular(4),
            ),
            child: isText
                ? Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      InkWell(
                        key: ValueKey(
                          'cardEditorInlineHeader-${attachment.fileName}',
                        ),
                        onTapDown: (details) => lastAttachmentPressPosition =
                            details.globalPosition,
                        onTap: () => previewEditorAttachment(attachment),
                        onLongPress: () =>
                            handleEditorAttachmentLongPress(attachment),
                        child: header,
                      ),
                      content,
                    ],
                  )
                : InkWell(
                    onTapDown: (details) =>
                        lastAttachmentPressPosition = details.globalPosition,
                    onTap: () => previewEditorAttachment(attachment),
                    onLongPress: () =>
                        handleEditorAttachmentLongPress(attachment),
                    child: Padding(
                      padding: const EdgeInsets.all(8),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [header, const SizedBox(height: 6), content],
                      ),
                    ),
                  ),
          ),
        );
      },
    );
  }

  void saveCard() {
    Navigator.pop(context, buildDraft());
  }

  SecretItem buildDraft() => SecretItem(
        id: widget.initial?.id ?? makeId('item'),
        templateId: templateId,
        title: title.text.trim().isEmpty ? template.name : title.text.trim(),
        category: category.text.trim(),
        colorId: colorId,
        values: {
          for (final field in allCardFields)
            if (cardFieldValueIsPopulated(
              field.type == 'url'
                  ? normalizeUrlInput(values[field.id]?.text ?? '')
                  : (values[field.id]?.text.trim() ?? ''),
            ))
              field.id: field.type == 'url'
                  ? normalizeUrlInput(values[field.id]?.text ?? '')
                  : (values[field.id]?.text.trim() ?? ''),
        },
        attachments: [...attachments],
        modifiedAt: DateTime.now().toUtc(),
        hitCount: widget.initial?.hitCount ?? 0,
        iconId: iconId,
        backgroundImageBase64: backgroundImageBase64,
        spbColor: spbColor,
        fieldOrder: [...fieldOrder],
        hiddenFieldIds: {...hiddenFieldIds},
        customFields: [...customFields],
      );

  String get selectedCategoryValue {
    final dropdownValues = <String>{
      emptyCategoryValue,
      ...widget.categories,
      newCategoryValue,
    }.toList();
    return dropdownValues.contains(categorySelection)
        ? categorySelection
        : newCategoryValue;
  }

  Widget categoryDropdown({required bool includeMenuIcons}) {
    return SizedBox(
      height: 45,
      child: DropdownButtonFormField<String>(
        key: const Key('cardCategoryField'),
        isExpanded: true,
        initialValue: selectedCategoryValue,
        decoration: const InputDecoration(
          labelText: 'Папка / каталог',
          hintText: 'Место размещения карточки',
          border: OutlineInputBorder(),
          isDense: true,
          contentPadding: EdgeInsets.symmetric(horizontal: 12, vertical: 7),
        ),
        items: [
          DropdownMenuItem(
            value: emptyCategoryValue,
            child: includeMenuIcons
                ? cardCategoryMenuLabel(
                    emptyCategoryValue,
                    'Без категории',
                    'folder',
                  )
                : const Text('Без категории'),
          ),
          ...widget.categories.map(
            (entry) => DropdownMenuItem(
              value: entry,
              child: includeMenuIcons
                  ? cardCategoryMenuLabel(
                      entry,
                      entry,
                      widget.categoryIcons[entry] ?? 'folder',
                    )
                  : Text(entry),
            ),
          ),
          DropdownMenuItem(
            value: newCategoryValue,
            child: includeMenuIcons
                ? cardCategoryMenuLabel(
                    newCategoryValue,
                    'Создать новую категорию',
                    'folder',
                  )
                : const Text('Создать новую категорию'),
          ),
        ],
        selectedItemBuilder: includeMenuIcons
            ? (context) => [
                  const Align(
                    alignment: Alignment.centerLeft,
                    child: Text(
                      'Без категории',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  for (final entry in widget.categories)
                    Align(
                      alignment: Alignment.centerLeft,
                      child: Text(
                        entry,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  const Align(
                    alignment: Alignment.centerLeft,
                    child: Text(
                      'Создать новую категорию',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ]
            : null,
        onChanged: (value) {
          rememberCurrentAction();
          setState(() {
            categorySelection = value ?? emptyCategoryValue;
            if (categorySelection == emptyCategoryValue) {
              category.clear();
            } else if (categorySelection != newCategoryValue) {
              category.text = categorySelection;
            }
          });
        },
      ),
    );
  }

  Widget cardCategoryMenuLabel(String value, String label, String iconId) {
    return ObjectSelectionMenuLabel(
      label,
      key: ValueKey('cardCategoryMenuIcon-$value'),
      image: value == newCategoryValue
          ? templateIconWidget(
              'spb://apk_icons/res/drawable-hdpi/icon_add_folder.png',
              size: 24,
              scaleOriginalToFit: true)
          : templateIconWidget(iconId, size: 24, scaleOriginalToFit: true),
    );
  }

  Widget newCategoryEditor() {
    return SizedBox(
      height: 45,
      child: TextField(
        key: const Key('cardNewCategoryField'),
        controller: category,
        onTap: rememberCurrentAction,
        contextMenuBuilder: desktopCardTextContextMenu,
        decoration: const InputDecoration(
          labelText: 'Новая папка / каталог',
          hintText: 'Например: Финансы / Банк',
          border: OutlineInputBorder(),
          isDense: true,
          contentPadding: EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        ),
      ),
    );
  }

  TextInputType keyboardTypeForField(FieldDefinition field) {
    if (field.type == 'url') return TextInputType.url;
    if (field.type == 'date') return TextInputType.datetime;
    return TextInputType.text;
  }

  List<TextInputFormatter>? inputFormattersForField(FieldDefinition field) {
    if (field.type == 'date') return [DateTextInputFormatter()];
    return null;
  }

  String? hintTextForField(FieldDefinition field) {
    if (field.type == 'url') return 'https://example.com';
    if (field.type == 'date') return 'дд.мм.гггг';
    return null;
  }

  Widget? fieldSuffixIcon(
    FieldDefinition field,
    TextEditingController controller,
    bool visible,
  ) {
    final buttons = <Widget>[];
    if (field.type == 'date') {
      buttons.add(
        IconButton(
          tooltip: 'Выбрать дату',
          icon: const Icon(Icons.calendar_month_outlined),
          onPressed: () => pickDateForField(controller),
        ),
      );
    }
    if (fieldDefinitionIsSecret(field)) {
      buttons.add(
        IconButton(
          tooltip: visible ? 'Скрыть' : 'Показать',
          icon: Icon(visible ? Icons.visibility_off : Icons.visibility),
          onPressed: () => setState(() {
            visible
                ? visibleSecrets.remove(field.id)
                : visibleSecrets.add(field.id);
          }),
        ),
      );
    }
    if (buttons.isEmpty) return null;
    if (buttons.length == 1) return buttons.single;
    return SizedBox(
      width: 96,
      child: Row(mainAxisSize: MainAxisSize.min, children: buttons),
    );
  }

  Future<void> pickDateForField(TextEditingController controller) async {
    final initialDate = parseDateInput(controller.text) ?? DateTime.now();
    final picked = await showDatePicker(
      context: context,
      initialDate: initialDate.year < 1900 || initialDate.year > 2200
          ? DateTime.now()
          : initialDate,
      firstDate: DateTime(1900),
      lastDate: DateTime(2200),
    );
    if (picked == null) return;
    rememberCurrentAction();
    setState(() => controller.text = formatDateInput(picked));
  }

  List<SecretAttachment> get activeAttachments => attachments
      .where(
        (attachment) => !attachment.deleted && attachment.decodeError == null,
      )
      .toList(growable: false);

  SecretAttachment? editorAttachmentAt(Offset globalPosition) =>
      attachmentAtGlobalPosition(
        context,
        globalPosition,
        activeAttachments,
        const [
          'cardEditorAttachment-',
          'cardEditorInlineAttachment-',
        ],
      );

  bool pointIsInsideEditorTextField(Offset globalPosition) {
    var inside = false;
    void visit(Element element) {
      if (inside) return;
      if (element.widget is EditableText) {
        final renderObject = element.renderObject;
        if (renderObject is RenderBox && renderObject.hasSize) {
          final bounds = Rect.fromPoints(
              renderObject.localToGlobal(Offset.zero),
              renderObject
                  .localToGlobal(renderObject.size.bottomRight(Offset.zero)));
          inside = bounds.contains(globalPosition);
        }
      }
      if (!inside) element.visitChildren(visit);
    }

    (context as Element).visitChildren(visit);
    return inside;
  }

  bool get hasEditorBackgroundImage =>
      backgroundImageBase64?.isNotEmpty == true;

  void cancelEditorBackgroundLongPress() {
    backgroundLongPressTimer?.cancel();
    backgroundLongPressTimer = null;
    backgroundLongPressPointer = null;
    backgroundLongPressOrigin = null;
  }

  void handleEditorSurfacePointerDown(PointerDownEvent event) {
    final attachment = editorAttachmentAt(event.position);
    if (event.buttons & kSecondaryMouseButton != 0) {
      if (pointIsInsideEditorTextField(event.position)) return;
      if (attachment != null) {
        lastAttachmentPressPosition = event.position;
        unawaited(handleEditorAttachmentLongPress(attachment));
      } else if (hasEditorBackgroundImage) {
        unawaited(showEditorBackgroundImageMenu(event.position));
      }
      return;
    }
    final isPrimaryPointer = event.buttons & kPrimaryMouseButton != 0 ||
        event.kind == PointerDeviceKind.touch;
    if (!usesAttachmentContextMenu ||
        !isPrimaryPointer ||
        !hasEditorBackgroundImage ||
        attachment != null ||
        pointIsInsideEditorTextField(event.position)) {
      return;
    }
    cancelEditorBackgroundLongPress();
    backgroundLongPressPointer = event.pointer;
    backgroundLongPressOrigin = event.position;
    backgroundLongPressTimer = Timer(kLongPressTimeout, () {
      final position = backgroundLongPressOrigin;
      cancelEditorBackgroundLongPress();
      if (position != null && mounted) {
        unawaited(showEditorBackgroundImageMenu(position));
      }
    });
  }

  void handleEditorSurfacePointerMove(PointerMoveEvent event) {
    if (event.pointer != backgroundLongPressPointer) return;
    final origin = backgroundLongPressOrigin;
    if (origin != null && (event.position - origin).distance > kTouchSlop) {
      cancelEditorBackgroundLongPress();
    }
  }

  void handleEditorSurfacePointerEnd(PointerEvent event) {
    if (event.pointer == backgroundLongPressPointer) {
      cancelEditorBackgroundLongPress();
    }
  }

  Future<Uint8List> editorAttachmentBytes(SecretAttachment attachment) async {
    if (attachment.pendingBytes != null) {
      return Uint8List.fromList(attachment.pendingBytes!);
    }
    final loader = widget.loadAttachmentBytes;
    if (loader == null || attachment.id.isEmpty) return Uint8List(0);
    return Uint8List.fromList(await loader(attachment.id));
  }

  Future<void> previewEditorAttachment(SecretAttachment attachment) async {
    try {
      final bytes = await editorAttachmentBytes(attachment);
      if (bytes.isEmpty) return;
      if (!mounted) return;
      await openAttachmentBytesWithSystem(attachment.fileName, bytes);
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Не удалось открыть вложение: $error')),
      );
    }
  }

  Future<void> copyEditorAttachment(SecretAttachment attachment) async {
    try {
      final bytes = await editorAttachmentBytes(attachment);
      if (bytes.isEmpty) return;
      await copyAttachmentBytesToClipboard(attachment.fileName, bytes);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Вложение скопировано')),
      );
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Не удалось скопировать вложение: $error')),
      );
    }
  }

  Future<void> shareEditorAttachment(SecretAttachment attachment) async {
    try {
      final bytes = await editorAttachmentBytes(attachment);
      if (bytes.isEmpty) return;
      await shareAttachmentBytesWithSystem(attachment.fileName, bytes);
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Не удалось поделиться вложением: $error')),
      );
    }
  }

  Uint8List editorBackgroundImageBytes() {
    final encoded = backgroundImageBase64;
    if (encoded == null || encoded.isEmpty) return Uint8List(0);
    return base64Decode(encoded);
  }

  Future<void> saveEditorBackgroundImage() async {
    try {
      final bytes = editorBackgroundImageBytes();
      if (bytes.isEmpty) return;
      final path = await FilePicker.platform.saveFile(
        dialogTitle: 'Сохранить изображение',
        fileName: cardBackgroundImageFileName(title.text, bytes),
        bytes: Platform.isAndroid || Platform.isIOS ? bytes : null,
        lockParentWindow: true,
      );
      if (path != null && !Platform.isAndroid && !Platform.isIOS) {
        ensureTargetIsNotActiveVault(path);
        await writeBytesAtomically(File(path), bytes);
      }
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Не удалось сохранить изображение: $error')),
      );
    }
  }

  Future<void> copyEditorBackgroundImage() async {
    try {
      final bytes = editorBackgroundImageBytes();
      if (bytes.isEmpty) return;
      final fileName = cardBackgroundImageFileName(title.text, bytes);
      await copyAttachmentBytesToClipboard(fileName, bytes);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Изображение скопировано')),
      );
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Не удалось скопировать изображение: $error')),
      );
    }
  }

  Future<void> shareEditorBackgroundImage() async {
    try {
      final bytes = editorBackgroundImageBytes();
      if (bytes.isEmpty) return;
      final fileName = cardBackgroundImageFileName(title.text, bytes);
      await shareAttachmentBytesWithSystem(fileName, bytes);
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Не удалось поделиться изображением: $error')),
      );
    }
  }

  Future<void> showEditorBackgroundImageMenu(Offset globalPosition) async {
    final selected = await showAttachmentContextMenu(
      context,
      globalPosition,
      allowCopy: true,
      allowShare: supportsAttachmentSharing,
    );
    if (!mounted) return;
    switch (selected) {
      case AttachmentContextAction.saveAs:
        await saveEditorBackgroundImage();
        break;
      case AttachmentContextAction.copy:
        await copyEditorBackgroundImage();
        break;
      case AttachmentContextAction.share:
        await shareEditorBackgroundImage();
        break;
      case null:
        break;
    }
  }

  Future<void> handleEditorAttachmentLongPress(
    SecretAttachment attachment,
  ) async {
    if (!usesAttachmentContextMenu) {
      await previewEditorAttachment(attachment);
      return;
    }
    final media = MediaQuery.sizeOf(context);
    final selected = await showAttachmentContextMenu(
      context,
      lastAttachmentPressPosition ?? Offset(media.width / 2, media.height / 2),
      allowCopy: attachmentCanBeCopied(attachment.fileName),
      allowShare: supportsAttachmentSharing,
    );
    if (!mounted) return;
    switch (selected) {
      case AttachmentContextAction.saveAs:
        await exportAttachment(attachment);
        break;
      case AttachmentContextAction.copy:
        await copyEditorAttachment(attachment);
        break;
      case AttachmentContextAction.share:
        await shareEditorAttachment(attachment);
        break;
      case null:
        break;
    }
  }

  Future<SecretAttachment?> chooseEditorAttachment(String titleText) async {
    final source = activeAttachments;
    if (source.isEmpty) return null;
    if (source.length == 1) return source.single;
    return showDialog<SecretAttachment>(
      context: context,
      builder: (context) => SimpleDialog(
        title: Text(titleText),
        children: [
          for (final attachment in source)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(context, attachment),
              child: Text(attachment.fileName),
            ),
        ],
      ),
    );
  }

  Future<void> chooseAttachmentToExport() async {
    final selected = await chooseEditorAttachment('Сохранить вложение');
    if (selected != null) await exportAttachment(selected);
  }

  Future<void> chooseAttachmentToDelete() async {
    final selected = await chooseEditorAttachment('Удалить вложение');
    if (selected == null || !mounted) return;
    rememberCurrentAction();
    setState(() {
      attachments = [
        for (final attachment in attachments)
          if (identical(attachment, selected))
            attachment.copyWith(deleted: true)
          else
            attachment,
      ];
    });
  }

  Widget buildAddAttachmentButton() {
    Widget button = SpbGradientActionButton(
      key: const Key('cardEditorAddAttachmentButton'),
      icon: attachmentDropActive ? Icons.file_download_done : Icons.add,
      tooltip: attachmentDropActive
          ? 'Отпустите файл, чтобы прикрепить'
          : 'Загрузить вложение',
      tooltipPreferBelow: defaultTargetPlatform != TargetPlatform.android,
      colors: attachmentDropActive
          ? const [Color(0xff83bdff), Color(0xff0068dd)]
          : const [Color(0xff5b9dff), Color(0xff0752b5)],
      onTap: addAttachment,
    );

    if (Platform.isWindows) {
      button = GestureDetector(
        behavior: HitTestBehavior.translucent,
        onSecondaryTapDown: (details) =>
            showAttachmentPasteMenu(details.globalPosition),
        child: button,
      );
    }

    if (Platform.isWindows) {
      button = DropTarget(
        onDragEntered: (_) {
          if (mounted) setState(() => attachmentDropActive = true);
        },
        onDragExited: (_) {
          if (mounted) setState(() => attachmentDropActive = false);
        },
        onDragDone: (details) async {
          if (mounted) setState(() => attachmentDropActive = false);
          await addDroppedAttachments(details.files);
        },
        child: button,
      );
    }
    if (Platform.isAndroid) {
      button = AndroidExternalDropTarget(
        onHover: (value) {
          if (mounted && attachmentDropActive != value) {
            setState(() => attachmentDropActive = value);
          }
        },
        onDrop: addAndroidDroppedAttachments,
        child: button,
      );
    }
    return button;
  }

  Future<void> addAndroidDroppedAttachments(
    List<AndroidDropFile> droppedFiles,
  ) async {
    final pending = <SecretAttachment>[];
    var failed = 0;
    for (final droppedFile in droppedFiles) {
      try {
        final bytes = await File(droppedFile.path).readAsBytes();
        if (bytes.isEmpty) {
          failed++;
          continue;
        }
        pending.add(
          SecretAttachment(
            id: '',
            fileName: droppedFile.name.trim().isEmpty
                ? 'attachment'
                : droppedFile.name.trim(),
            size: bytes.length,
            pendingBytes: bytes,
          ),
        );
      } catch (_) {
        failed++;
      }
    }
    addPendingAttachments(pending);
    if (failed > 0 && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Не удалось прикрепить файлов: $failed')),
      );
    }
  }

  void addPendingAttachments(List<SecretAttachment> pending) {
    if (pending.isEmpty || !mounted) return;
    rememberCurrentAction();
    setState(() => attachments = [...attachments, ...pending]);
  }

  Future<void> addDroppedAttachments(List<DropItem> droppedFiles) async {
    final pending = <SecretAttachment>[];
    var failed = 0;
    for (final droppedFile in droppedFiles) {
      try {
        final bytes = await droppedFile.readAsBytes();
        if (bytes.isEmpty) {
          failed++;
          continue;
        }
        final rawName = droppedFile.name.trim();
        pending.add(
          SecretAttachment(
            id: '',
            fileName: rawName.isEmpty ? 'attachment' : rawName,
            size: bytes.length,
            pendingBytes: bytes,
          ),
        );
      } catch (_) {
        failed++;
      }
    }
    addPendingAttachments(pending);
    if (failed > 0 && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            failed == 1
                ? 'Не удалось прикрепить один из файлов'
                : 'Не удалось прикрепить файлов: $failed',
          ),
        ),
      );
    }
  }

  Future<void> showAttachmentPasteMenu(Offset globalPosition) async {
    Uint8List? clipboardImage;
    try {
      final clipboardBitmap =
          await windowChannel.invokeMethod<Uint8List>('readClipboardImage');
      if (clipboardBitmap != null) {
        final decoded = image.decodeImage(clipboardBitmap);
        if (decoded != null) {
          clipboardImage = Uint8List.fromList(image.encodePng(decoded));
        }
      }
    } catch (_) {
      return;
    }
    if (!mounted || clipboardImage == null || clipboardImage.isEmpty) return;
    final overlay = Overlay.of(context).context.findRenderObject() as RenderBox;
    final selected = await showSkinMenu<String>(
      context: context,
      position: RelativeRect.fromRect(
        overlay.globalToLocal(globalPosition) & Size.zero,
        Offset.zero & overlay.size,
      ),
      items: const [
        PopupMenuItem<String>(
          key: Key('cardEditorPasteAttachmentMenuItem'),
          value: 'paste',
          child: ContextMenuLabel('Paste', icon: Icons.content_paste),
        ),
      ],
    );
    if (selected != 'paste' || !mounted) return;
    final now = DateTime.now();
    String twoDigits(int value) => value.toString().padLeft(2, '0');
    final fileName =
        '${now.year}-${twoDigits(now.month)}-${twoDigits(now.day)}-'
        '${twoDigits(now.hour)}-${twoDigits(now.minute)}.png';
    addPendingAttachments([
      SecretAttachment(
        id: '',
        fileName: fileName,
        size: clipboardImage.length,
        pendingBytes: clipboardImage,
      ),
    ]);
  }

  Future<void> addAttachment() async {
    final picked = await FilePicker.platform.pickFiles(withData: true);
    final file = picked?.files.single;
    if (file == null) return;
    final bytes = file.bytes ??
        (file.path == null ? null : await File(file.path!).readAsBytes());
    if (bytes == null) return;
    addPendingAttachments([
      SecretAttachment(
        id: '',
        fileName: file.name,
        size: bytes.length,
        pendingBytes: bytes,
      ),
    ]);
  }

  Future<void> exportAttachment(SecretAttachment attachment) async {
    try {
      final data = await editorAttachmentBytes(attachment);
      if (data.isEmpty) return;
      final export = gallerySafeAttachmentExport(attachment.fileName, data);
      final path = await FilePicker.platform.saveFile(
        dialogTitle: 'Сохранить вложение',
        fileName: export.fileName,
        bytes: Platform.isAndroid || Platform.isIOS ? export.bytes : null,
        lockParentWindow: true,
      );
      if (path != null && !Platform.isAndroid && !Platform.isIOS) {
        ensureTargetIsNotActiveVault(path);
        await writeBytesAtomically(File(path), export.bytes);
      }
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Не удалось сохранить вложение: $error')),
      );
    }
  }
}

enum TemplatePreviewAction { edit, delete, close }

class TemplatePreviewDialog extends StatelessWidget {
  const TemplatePreviewDialog({required this.template, super.key});

  final CardTemplate template;

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.sizeOf(context);
    final fullScreen = Platform.isAndroid || media.width < 700;
    // Dark draws the template on the main theme colour, like a card.
    final backgroundColor = skinIsDark(context)
        ? skinCardSurface(context, templateDisplayColor(template))
        : skinCardWindowBackground(
            context,
            templateDisplayBackground(template),
          );
    Uint8List? customIconBytes;
    try {
      final encoded = template.embeddedIconBase64;
      if (encoded != null) customIconBytes = base64Decode(encoded);
    } catch (_) {
      customIconBytes = null;
    }
    return Align(
      alignment: Alignment.center,
      child: Material(
        color: skinDialogBackground(context),
        elevation: 24,
        clipBehavior: Clip.antiAlias,
        shape: skinDialogShape(context),
        child: SizedBox(
          key: const Key('templatePreviewSurface'),
          width: fullScreen ? media.width : min(media.width - 24, 720),
          height: fullScreen ? media.height : min(media.height - 24, 760),
          child: Column(
            children: [
              Container(
                height: 48,
                padding: const EdgeInsets.symmetric(horizontal: 10),
                decoration: skinDialogHeaderDecoration(context),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        template.displayName,
                        key: const Key('templatePreviewTitle'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 18),
                      ),
                    ),
                  ],
                ),
              ),
              Expanded(
                child: ColoredBox(
                  key: const Key('templatePreviewBackground'),
                  color: backgroundColor,
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.fromLTRB(14, 14, 14, 18),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Center(
                          child: Container(
                            key: const Key('templatePreviewIcon'),
                            width: 112,
                            height: 112,
                            alignment: Alignment.center,
                            decoration: BoxDecoration(
                              color: skinFrameFill(context),
                              border: skinFrameBorder(context),
                              borderRadius: BorderRadius.circular(
                                  skinFrameRadius(context, 5)),
                              boxShadow: skinFrameShadow(context),
                            ),
                            child: customIconBytes == null
                                ? templateIconWidget(
                                    template.iconId,
                                    size:
                                        112 * WorkspaceGeometry.framedIconScale,
                                    color: skinIsDark(context)
                                        ? skinTileForPalette(
                                            WalletSkinTokens.of(context),
                                            templateDisplayColor(template),
                                          ).icon
                                        : pictogramColorForBackground(
                                            backgroundColor,
                                          ),
                                    scaleOriginalToFit: true,
                                  )
                                : Image.memory(
                                    customIconBytes,
                                    width:
                                        112 * WorkspaceGeometry.framedIconScale,
                                    height:
                                        112 * WorkspaceGeometry.framedIconScale,
                                    fit: BoxFit.contain,
                                    filterQuality: FilterQuality.medium,
                                  ),
                          ),
                        ),
                        const SizedBox(height: 16),
                        for (final field in template.fields)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 10),
                            child: TextFormField(
                              key: ValueKey('templatePreviewField-${field.id}'),
                              initialValue: '',
                              readOnly: true,
                              minLines: field.type == 'multiline_note' ? 3 : 1,
                              maxLines: field.type == 'multiline_note' ? 5 : 1,
                              decoration: InputDecoration(
                                labelText: field.label,
                                hintText: _fieldTypeLabel(field.type),
                                prefixIcon: Icon(_fieldTypeIcon(field.type)),
                                border: const OutlineInputBorder(),
                                filled: true,
                                fillColor: backgroundColor,
                                isDense: true,
                                contentPadding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                  vertical: 8,
                                ),
                                prefixIconConstraints:
                                    const BoxConstraints.tightFor(
                                  width: 40,
                                  height: 40,
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              ),
              previewActions(context),
            ],
          ),
        ),
      ),
    );
  }

  Widget previewActions(BuildContext context) => Container(
        padding: const EdgeInsets.fromLTRB(10, 7, 10, 7),
        decoration: skinDialogFooterDecoration(context),
        child: Row(
          children: [
            const Spacer(),
            SpbGradientActionButton(
              key: const Key('templatePreviewEditButton'),
              icon: Icons.edit,
              tooltip: 'Редактировать шаблон',
              tooltipPreferBelow:
                  defaultTargetPlatform != TargetPlatform.android,
              colors: const [Color(0xff5bc96d), Color(0xff08772f)],
              onTap: () => Navigator.pop(context, TemplatePreviewAction.edit),
            ),
            const SizedBox(width: 6),
            SpbGradientActionButton(
              key: const Key('templatePreviewDeleteButton'),
              icon: Icons.delete_outline,
              tooltip: 'Удалить шаблон',
              tooltipPreferBelow:
                  defaultTargetPlatform != TargetPlatform.android,
              colors: const [Color(0xffffdc58), Color(0xffc58a00)],
              onTap: () => Navigator.pop(context, TemplatePreviewAction.delete),
            ),
            const SizedBox(width: 6),
            SpbGradientActionButton(
              key: const Key('templatePreviewCloseButton'),
              icon: Icons.close,
              tooltip: 'Закрыть просмотр',
              tooltipPreferBelow:
                  defaultTargetPlatform != TargetPlatform.android,
              colors: const [Color(0xffff5a5f), Color(0xffa90000)],
              onTap: () => Navigator.pop(context, TemplatePreviewAction.close),
            ),
          ],
        ),
      );

  static IconData _fieldTypeIcon(String type) => switch (type) {
        'password' || 'custom_secret' => Icons.lock_outline,
        'username' => Icons.person_outline,
        'url' => Icons.link,
        'email' => Icons.email_outlined,
        'phone' => Icons.phone_outlined,
        'date' => Icons.calendar_today_outlined,
        'number' => Icons.numbers,
        'totp' => Icons.timer_outlined,
        'multiline_note' => Icons.notes,
        _ => Icons.text_fields,
      };

  static String _fieldTypeLabel(String type) => switch (type) {
        'password' => 'Пароль',
        'custom_secret' => 'Секрет',
        'username' => 'Логин',
        'url' => 'Сайт',
        'email' => 'Email',
        'phone' => 'Телефон',
        'date' => 'Дата',
        'number' => 'Число',
        'totp' => 'TOTP',
        'multiline_note' => 'Большая строка',
        _ => 'Маленькая строка',
      };
}

class TemplateEditorDialog extends StatefulWidget {
  const TemplateEditorDialog({
    this.initial,
    this.initialCategoryPath = '',
    this.fromCard = false,
    this.templateFolders = const [],
    this.cardSourceTemplate,
    super.key,
  });

  final CardTemplate? initial;
  final String initialCategoryPath;
  final bool fromCard;
  final List<String> templateFolders;
  final CardTemplate? cardSourceTemplate;

  @override
  State<TemplateEditorDialog> createState() => _TemplateEditorDialogState();
}

class TemplateFieldDraft {
  TemplateFieldDraft(FieldDefinition field)
      : id = field.id,
        type = field.type == 'totp' ? 'url' : field.type,
        label = TextEditingController(text: field.label);

  final String id;
  final TextEditingController label;
  String type;
  bool get secret => fieldTypeIsSecret(type);

  void dispose() => label.dispose();

  FieldDefinition toField() => FieldDefinition(
        id: id,
        label: label.text.trim().isEmpty ? 'Поле' : label.text.trim(),
        type: type,
        secret: secret,
      );
}

class TemplateFieldSnapshot {
  const TemplateFieldSnapshot({
    required this.id,
    required this.label,
    required this.type,
  });

  final String id;
  final String label;
  final String type;
}

class TemplateEditorSnapshot {
  const TemplateEditorSnapshot({
    required this.name,
    required this.iconId,
    required this.colorId,
    required this.categoryPath,
    this.spbColor,
    this.customIconBase64,
    this.customIconFileName,
    required this.fields,
  });

  final String name;
  final String iconId;
  final String colorId;
  final String categoryPath;
  final int? spbColor;
  final String? customIconBase64;
  final String? customIconFileName;
  final List<TemplateFieldSnapshot> fields;

  String get signature => [
        name,
        iconId,
        colorId,
        categoryPath,
        spbColor?.toString() ?? '',
        customIconBase64 ?? '',
        customIconFileName ?? '',
        for (final field in fields)
          '${field.id}\u0001${field.label}\u0001${field.type}',
      ].join('\u0002');
}

class _TemplateEditorDialogState extends State<TemplateEditorDialog> {
  late final TextEditingController name;
  final ScrollController editorScrollController = ScrollController();
  late String iconId;
  late String colorId;
  late String categoryPath;
  bool invalidName = false;
  int? spbColor;
  Uint8List? customIconBytes;
  String? customIconFileName;
  late final List<TemplateFieldDraft> fields;
  final List<TemplateEditorSnapshot> undoHistory = [];
  late String observedName;
  final Map<String, String> observedFieldLabels = {};

  Color get retroEditorBackgroundColor => spbColor == null
      ? colorById(colorId).bg
      : Color(0xff000000 | (spbColor! & 0x00ffffff));

  SkinTilePair get skinEditorTile {
    final t = WalletSkinTokens.of(context);
    return spbColor == null
        ? skinTileForPalette(t, colorById(colorId))
        : t.customTile(retroEditorBackgroundColor);
  }

  /// Surface colour of the editor; Retro keeps the stored card colour, Dark
  /// uses the main theme colour (see skinCardSurface).
  Color get editorBackgroundColor => WalletSkinTokens.of(context).isRetro
      ? retroEditorBackgroundColor
      : skinIsDark(context)
          ? WalletSkinTokens.of(context).bg
          : skinCardWindowBackground(context, skinEditorTile.tile);

  /// Field fill on the editor surface.
  // Dark fields show the editor surface (see skinCardFieldsTheme).
  Color get editorFieldFill => WalletSkinTokens.of(context).isRetro
      ? retroEditorBackgroundColor
      : skinIsDark(context)
          ? Colors.transparent
          : WalletSkinTokens.of(context).surface.withValues(alpha: 0.92);

  /// Colour of single-colour pictograms on the editor surface.
  Color get editorPictogramColor => WalletSkinTokens.of(context).isRetro
      ? pictogramColorForBackground(retroEditorBackgroundColor)
      : skinEditorTile.icon;

  @override
  void initState() {
    super.initState();
    name = TextEditingController(text: widget.initial?.displayName ?? '');
    final initialIconId = widget.initial?.iconId;
    iconId = initialIconId ?? spbPasswordTemplateIconAsset;
    colorId = widget.initial?.colorId ?? 'template_white';
    categoryPath =
        widget.initial?.displayCategoryPath ?? widget.initialCategoryPath;
    spbColor = widget.initial?.spbColor;
    customIconBytes = widget.initial?.embeddedIconBase64 == null
        ? null
        : base64Decode(widget.initial!.embeddedIconBase64!);
    customIconFileName = widget.initial?.iconFileName;
    final sourceFields = widget.initial?.fields ??
        const [
          FieldDefinition(id: 'username', label: 'Логин', type: 'username'),
          FieldDefinition(
            id: 'password',
            label: 'Пароль',
            type: 'password',
            secret: true,
          ),
          FieldDefinition(
            id: 'notes',
            label: 'Заметки',
            type: 'multiline_note',
          ),
        ];
    fields = [
      for (final field in sourceFields.where(
        (field) => field.id != spbDescriptionFieldId,
      ))
        TemplateFieldDraft(field),
    ];
    observedName = name.text;
    for (final field in fields) {
      observedFieldLabels[field.id] = field.label.text;
    }
  }

  @override
  void dispose() {
    name.dispose();
    for (final field in fields) {
      field.dispose();
    }
    editorScrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final mediaQuery = MediaQuery.of(context);
    final media = mediaQuery.size;
    final keyboardInset = mediaQuery.viewInsets.bottom;
    final availableHeight = max(0.0, media.height - keyboardInset);
    final fullScreen = Platform.isAndroid || media.width < 700;
    return AnimatedPadding(
      duration: const Duration(milliseconds: 180),
      curve: Curves.easeOut,
      padding: EdgeInsets.only(bottom: keyboardInset),
      child: Align(
        alignment: Alignment.center,
        child: Material(
          color: skinDialogBackground(context),
          elevation: 24,
          clipBehavior: Clip.antiAlias,
          shape: skinDialogShape(context),
          child: SizedBox(
            key: const Key('templateEditorSurface'),
            width: fullScreen ? media.width : min(media.width - 24, 720),
            height:
                fullScreen ? availableHeight : max(0.0, availableHeight - 24),
            child: Column(
              children: [
                templateTitleBar(),
                Expanded(
                  child: ColoredBox(
                    key: const Key('templateEditorBackground'),
                    color: editorBackgroundColor,
                    child: Scrollbar(
                      controller: editorScrollController,
                      thumbVisibility: true,
                      interactive: true,
                      child: SingleChildScrollView(
                        controller: editorScrollController,
                        padding: const EdgeInsets.fromLTRB(14, 14, 14, 12),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            if (widget.fromCard) ...[
                              const Text(
                                'Карточка сохранена. Изменить действующий шаблон '
                                'или создать новый для совместимости со SPB Wallet?',
                                key: Key('cardTemplateProposalText'),
                              ),
                              const SizedBox(height: 12),
                              if (widget.cardSourceTemplate != null) ...[
                                Text('«Изменить шаблон» обновит действующий '
                                    'шаблон «${widget.cardSourceTemplate!.displayName}» '
                                    'для всех связанных карточек.'),
                                const SizedBox(height: 12),
                              ],
                            ],
                            templateIconPicker(),
                            const SizedBox(height: 10),
                            if (widget.fromCard) ...[
                              templateIconPickerButtons(),
                              const SizedBox(height: 12),
                            ],
                            DropdownButtonFormField<String>(
                              key: Key(widget.fromCard
                                  ? 'cardTemplateFolder'
                                  : 'templateCategoryFolder'),
                              initialValue: categoryPath,
                              isExpanded: true,
                              decoration: const InputDecoration(
                                labelText: 'Категория (папка)',
                              ),
                              items: {
                                '',
                                categoryPath,
                                ...widget.templateFolders,
                              }
                                  .map((folder) => DropdownMenuItem(
                                        value: folder,
                                        child: ContextMenuLabel(
                                          folder.isEmpty ? 'Без папки' : folder,
                                          icon: Icons.folder_outlined,
                                          maxLines: 1,
                                        ),
                                      ))
                                  .toList(),
                              onChanged: (folder) => setState(() {
                                categoryPath = folder ?? '';
                              }),
                            ),
                            const SizedBox(height: 12),
                            Row(
                              children: [
                                Text(
                                  'Поля',
                                  style: Theme.of(context).textTheme.titleSmall,
                                ),
                                const Spacer(),
                                if (!widget.fromCard)
                                  TextButton.icon(
                                    key: const Key('templateAddFieldButton'),
                                    onPressed: addField,
                                    icon: const Icon(Icons.add),
                                    label: const Text('Добавить поле'),
                                  ),
                              ],
                            ),
                            const SizedBox(height: 8),
                            if (widget.fromCard)
                              for (final field in fields)
                                ListTile(
                                  key:
                                      ValueKey('cardTemplateField-${field.id}'),
                                  title: Text(field.label.text),
                                  subtitle: Text(
                                      TemplatePreviewDialog._fieldTypeLabel(
                                          field.type)),
                                )
                            else
                              ...fields.map(fieldEditor),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
                templateBottomBar(),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget templateTitleBar() {
    return Container(
      height: 48,
      padding: const EdgeInsets.symmetric(horizontal: 10),
      decoration: skinDialogHeaderDecoration(context),
      alignment: Alignment.centerLeft,
      child: Text(
        widget.fromCard
            ? 'Сохранить шаблон по карточке'
            : widget.initial?.displayName ?? 'Новый шаблон',
        key: const Key('templateTitleNameField'),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(fontSize: 18),
      ),
    );
  }

  Widget templateNameField() {
    return EnsureVisibleWhenFocused(
      child: SizedBox(
        height: 45,
        child: TextField(
          key: const Key('templateNameField'),
          controller: name,
          onChanged: (value) {
            rememberNameChange(value);
            if (invalidName) setState(() => invalidName = false);
          },
          decoration: InputDecoration(
            labelText: 'Название шаблона',
            border: const OutlineInputBorder(),
            filled: true,
            fillColor: editorFieldFill,
            isDense: true,
            contentPadding:
                const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            errorText: invalidName ? 'Название обязательно' : null,
          ),
        ),
      ),
    );
  }

  Widget templateIconPicker() {
    const dimension = 100.0;
    return LayoutBuilder(builder: (context, constraints) {
      final compact = constraints.maxWidth < 600 ||
          defaultTargetPlatform == TargetPlatform.android;
      return SizedBox(
        height: dimension,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            templateBoundIcon(
              dimension: dimension,
              iconSize: dimension * WorkspaceGeometry.framedIconScale,
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  templateNameField(),
                  const Spacer(),
                  ColorPicker(
                    value: colorId,
                    label: 'Выбор цвета шаблона',
                    keyPrefix: 'templateColor',
                    showLabel: !compact,
                    stretch: true,
                    onChanged: (value) {
                      rememberCurrentAction();
                      setState(() {
                        colorId = value;
                        spbColor = null;
                      });
                    },
                  ),
                ],
              ),
            ),
          ],
        ),
      );
    });
  }

  Widget templatePickerButton({
    required Key key,
    required String label,
    required IconData icon,
    required String tooltip,
    required VoidCallback? onPressed,
  }) {
    return Tooltip(
      message: tooltip,
      child: Opacity(
        opacity: onPressed == null ? 0.48 : 1,
        child: Material(
          key: key,
          color: Colors.transparent,
          child: InkWell(
            onTap: onPressed,
            borderRadius: BorderRadius.circular(5),
            child: Ink(
              height: 48,
              decoration: BoxDecoration(
                gradient: skinGrayGradient(context, const Color(0xff969696)),
                border: Border.all(color: skinGrayBorder(context)),
                borderRadius: BorderRadius.circular(5),
                boxShadow: skinGrayShadow(context),
              ),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(icon, size: 18, color: skinGrayForeground(context)),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    child: Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                          fontSize: 11, color: skinGrayForeground(context)),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget templateIconPickerButtons({
    bool singleRow = false,
    bool compactButtons = false,
    double buttonHeight = 48,
  }) {
    final buttons = [
      SpbGrayPickerButton(
        key: const Key('templateSpbDefaultButton'),
        label: 'SPB',
        icon: Icons.photo_library_outlined,
        tooltip: 'Иконки из базы SPB',
        onTap: pickSpbIcon,
        compact: compactButtons,
        height: buttonHeight,
      ),
      SpbGrayPickerButton(
        key: const Key('templatePictogramsButton'),
        label: 'пиктограммы',
        icon: Icons.category_outlined,
        tooltip: 'Выбрать пиктограмму',
        onTap: pickPictogram,
        compact: compactButtons,
        height: buttonHeight,
      ),
      SpbGrayPickerButton(
        key: const Key('templateBrandPicker'),
        label: 'Бренды',
        icon: Icons.storefront_outlined,
        tooltip: 'Иконки брендов',
        onTap: pickBrandIcon,
        compact: compactButtons,
        height: buttonHeight,
      ),
      SpbGrayPickerButton(
        key: const Key('templateIconsButton'),
        label: 'сторонние',
        icon: Icons.public_outlined,
        tooltip: 'Иконки Visual Studio',
        onTap: pickThirdPartyIcon,
        compact: compactButtons,
        height: buttonHeight,
      ),
      SpbGrayPickerButton(
        key: const Key('templateUploadIconButton'),
        label: 'загрузить иконку',
        icon: Icons.upload_file_outlined,
        tooltip: 'Загрузить файл PNG или ICO',
        onTap: pickCustomIconFile,
        compact: compactButtons,
        height: buttonHeight,
      ),
    ];
    return LayoutBuilder(
      builder: (context, constraints) {
        if (singleRow || constraints.maxWidth >= 420) {
          return Row(
            children: [
              for (var index = 0; index < buttons.length; index++) ...[
                if (index > 0) const SizedBox(width: 7),
                Expanded(child: buttons[index]),
              ],
            ],
          );
        }
        final width = (constraints.maxWidth - 7) / 2;
        return Wrap(
          spacing: 7,
          runSpacing: 7,
          children: [
            for (final button in buttons) SizedBox(width: width, child: button),
          ],
        );
      },
    );
  }

  Widget templateColorPicker() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          'Цвет шаблона',
          style: TextStyle(fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 6),
        Wrap(
          spacing: 5,
          runSpacing: 5,
          children: [
            for (final color in templateColorPalette)
              Tooltip(
                message: color.label,
                child: InkWell(
                  key: ValueKey('templateColor-${color.id}'),
                  onTap: () {
                    if (colorId == color.id) return;
                    rememberCurrentAction();
                    setState(() {
                      colorId = color.id;
                      spbColor = null;
                    });
                  },
                  borderRadius: BorderRadius.circular(4),
                  child: Container(
                    width: 30,
                    height: 27,
                    decoration: BoxDecoration(
                      color: swatchColor(context, color),
                      border: Border.all(
                        color: swatchBorder(context, colorId == color.id),
                        width: colorId == color.id ? 2.5 : 1,
                      ),
                      borderRadius: BorderRadius.circular(4),
                      boxShadow: const [
                        BoxShadow(
                          color: Color(0x1f000000),
                          offset: Offset(1, 1),
                          blurRadius: 2,
                        ),
                      ],
                    ),
                    child: colorId == color.id
                        ? const Icon(Icons.check, size: 17)
                        : null,
                  ),
                ),
              ),
          ],
        ),
      ],
    );
  }

  Widget templateBottomBar() {
    if (widget.fromCard) {
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
        decoration: skinDialogFooterDecoration(context),
        child: Wrap(
          alignment: WrapAlignment.end,
          spacing: 8,
          runSpacing: 8,
          children: [
            TextButton(
              key: const Key('cardTemplateDecline'),
              onPressed: () => Navigator.pop(context),
              child: const Text('Не сохранять шаблон'),
            ),
            if (widget.cardSourceTemplate != null)
              OutlinedButton(
                key: const Key('cardTemplateUpdate'),
                onPressed: () => saveTemplate(updateCurrent: true),
                child: const Text('Изменить шаблон'),
              ),
            FilledButton(
              key: const Key('cardTemplateConfirm'),
              onPressed: saveTemplate,
              child: const Text('Создать новый шаблон'),
            ),
          ],
        ),
      );
    }
    return Container(
      height: 64,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      decoration: skinDialogFooterDecoration(context),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.end,
        children: [
          templateActionButton(
            key: const Key('templateUndoButton'),
            icon: Icons.undo,
            tooltip: 'Отменить последнее действие',
            colors: const [Color(0xffffdc58), Color(0xffc58a00)],
            onTap: undoHistory.isEmpty ? null : undoLastAction,
          ),
          const SizedBox(width: 6),
          ValueListenableBuilder<TextEditingValue>(
            valueListenable: name,
            builder: (context, value, child) {
              if (widget.initial == null && value.text.trim().isEmpty) {
                return const SizedBox.shrink();
              }
              return child!;
            },
            child: Padding(
              padding: const EdgeInsets.only(right: 6),
              child: templateActionButton(
                key: const Key('templateSaveButton'),
                icon: Icons.check,
                tooltip: 'Сохранить шаблон',
                colors: const [Color(0xff5bc96d), Color(0xff08772f)],
                onTap: saveTemplate,
              ),
            ),
          ),
          templateActionButton(
            key: const Key('templateCloseButton'),
            icon: Icons.close,
            tooltip: 'Закрыть без сохранения',
            colors: const [Color(0xffff5a5f), Color(0xffa90000)],
            onTap: () => Navigator.pop(context),
          ),
        ],
      ),
    );
  }

  Widget templateActionButton({
    required Key key,
    required IconData icon,
    required String tooltip,
    required List<Color> colors,
    required VoidCallback? onTap,
  }) {
    if (!WalletSkinTokens.of(context).isRetro) {
      return skinModernActionButton(
        context: context,
        key: key,
        icon: icon,
        tooltip: tooltip,
        colors: colors,
        onTap: onTap,
        tooltipPreferBelow: true,
      );
    }
    return Tooltip(
      message: tooltip,
      child: Opacity(
        opacity: onTap == null ? 0.55 : 1,
        child: Material(
          key: key,
          color: Colors.transparent,
          child: InkWell(
            onTap: onTap,
            child: Ink(
              width: 38,
              height: 34,
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: colors,
                ),
                border: Border.all(color: const Color(0xff56636c)),
                borderRadius: BorderRadius.circular(3),
              ),
              child: Icon(icon, color: Colors.white, size: 22),
            ),
          ),
        ),
      ),
    );
  }

  Widget fieldEditor(TemplateFieldDraft field) {
    return EnsureVisibleWhenFocused(
      child: Card(
        key: ValueKey('templateField-${field.id}'),
        elevation: 0,
        color: editorBackgroundColor,
        surfaceTintColor: Colors.transparent,
        child: Padding(
          padding: const EdgeInsets.all(8),
          child: Column(
            children: [
              Row(
                children: [
                  Expanded(
                    child: SizedBox(
                      height: 36,
                      child: TextField(
                        key: ValueKey('templateFieldName-${field.id}'),
                        controller: field.label,
                        onChanged: (value) =>
                            rememberFieldLabelChange(field.id, value),
                        decoration: InputDecoration(
                          labelText: 'Название поля',
                          border: const OutlineInputBorder(),
                          filled: true,
                          fillColor: editorFieldFill,
                          isDense: true,
                          contentPadding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 6,
                          ),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 7),
                  fieldMoveButtons(field),
                ],
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: SizedBox(
                      height: 36,
                      child: DropdownButtonFormField<String>(
                        key: ValueKey('templateFieldType-${field.id}'),
                        initialValue: field.type,
                        isExpanded: true,
                        decoration: InputDecoration(
                          labelText: 'Тип',
                          border: const OutlineInputBorder(),
                          filled: true,
                          fillColor: editorFieldFill,
                          isDense: true,
                          contentPadding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 5,
                          ),
                        ),
                        items: const [
                          DropdownMenuItem(
                            value: 'text',
                            child: ContextMenuLabel('Маленькая строка',
                                icon: Icons.short_text, maxLines: 1),
                          ),
                          DropdownMenuItem(
                            value: 'username',
                            child: ContextMenuLabel('Логин',
                                icon: Icons.person_outline, maxLines: 1),
                          ),
                          DropdownMenuItem(
                            value: 'multiline_note',
                            child: ContextMenuLabel('Большая строка',
                                icon: Icons.notes, maxLines: 1),
                          ),
                          DropdownMenuItem(
                            value: 'password',
                            child: ContextMenuLabel('Пароль',
                                icon: Icons.lock_outline, maxLines: 1),
                          ),
                          DropdownMenuItem(
                            value: 'custom_secret',
                            child: ContextMenuLabel('Секрет',
                                icon: Icons.visibility_off_outlined,
                                maxLines: 1),
                          ),
                          DropdownMenuItem(
                            value: 'number',
                            child: ContextMenuLabel('Число',
                                icon: Icons.pin_outlined, maxLines: 1),
                          ),
                          DropdownMenuItem(
                            value: 'email',
                            child: ContextMenuLabel('Email',
                                icon: Icons.alternate_email, maxLines: 1),
                          ),
                          DropdownMenuItem(
                            value: 'phone',
                            child: ContextMenuLabel('Телефон',
                                icon: Icons.phone_outlined, maxLines: 1),
                          ),
                          DropdownMenuItem(
                              value: 'date',
                              child: ContextMenuLabel('Дата',
                                  icon: Icons.calendar_today_outlined,
                                  maxLines: 1)),
                          DropdownMenuItem(
                              value: 'url',
                              child: ContextMenuLabel('WEB',
                                  icon: Icons.language, maxLines: 1)),
                        ],
                        onChanged: (value) {
                          rememberCurrentAction();
                          setState(() => field.type = value ?? 'text');
                        },
                      ),
                    ),
                  ),
                  const SizedBox(width: 7),
                  fieldMoveButton(
                    key: ValueKey('templateFieldDelete-${field.id}'),
                    tooltip: 'Удалить поле',
                    icon: Icons.delete_outline,
                    height: 36,
                    onTap: fields.length <= 1 ? null : () => removeField(field),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget fieldMoveButtons(TemplateFieldDraft field) {
    final index = fields.indexOf(field);
    return SizedBox(
      width: 31,
      height: 36,
      child: Column(
        children: [
          fieldMoveButton(
            key: ValueKey('templateFieldUp-${field.id}'),
            icon: Icons.keyboard_arrow_up,
            tooltip: 'Переместить поле вверх',
            onTap: index > 0 ? () => moveField(field, -1) : null,
          ),
          const SizedBox(height: 2),
          fieldMoveButton(
            key: ValueKey('templateFieldDown-${field.id}'),
            icon: Icons.keyboard_arrow_down,
            tooltip: 'Переместить поле вниз',
            onTap: index < fields.length - 1 ? () => moveField(field, 1) : null,
          ),
        ],
      ),
    );
  }

  Widget fieldMoveButton({
    required Key key,
    required IconData icon,
    required String tooltip,
    required VoidCallback? onTap,
    double height = 17,
  }) {
    return Tooltip(
      message: tooltip,
      child: Opacity(
        opacity: onTap == null ? 0.45 : 1,
        child: Material(
          key: key,
          color: Colors.transparent,
          child: InkWell(
            onTap: onTap,
            borderRadius: BorderRadius.circular(3),
            child: Ink(
              width: 31,
              height: height,
              decoration: BoxDecoration(
                gradient: skinGrayGradient(context, const Color(0xff8d8d8d)),
                border: Border.all(color: skinGrayBorder(context)),
                borderRadius: BorderRadius.circular(3),
                boxShadow: skinGrayShadow(context),
              ),
              child: Icon(icon, size: 19, color: skinGrayForeground(context)),
            ),
          ),
        ),
      ),
    );
  }

  void addField() {
    rememberCurrentAction();
    setState(() {
      final field = TemplateFieldDraft(
        FieldDefinition(id: makeId('field'), label: 'Новое поле', type: 'text'),
      );
      fields.add(field);
      observedFieldLabels[field.id] = field.label.text;
    });
  }

  void removeField(TemplateFieldDraft field) {
    rememberCurrentAction();
    setState(() {
      fields.remove(field);
      observedFieldLabels.remove(field.id);
      field.dispose();
    });
  }

  void moveField(TemplateFieldDraft field, int offset) {
    final oldIndex = fields.indexOf(field);
    final newIndex = oldIndex + offset;
    if (oldIndex < 0 || newIndex < 0 || newIndex >= fields.length) return;
    rememberCurrentAction();
    setState(() {
      fields.removeAt(oldIndex);
      fields.insert(newIndex, field);
    });
  }

  TemplateEditorSnapshot currentSnapshot({
    String? nameOverride,
    String? fieldIdOverride,
    String? fieldLabelOverride,
  }) =>
      TemplateEditorSnapshot(
        name: nameOverride ?? name.text,
        iconId: iconId,
        colorId: colorId,
        categoryPath: categoryPath,
        spbColor: spbColor,
        customIconBase64:
            customIconBytes == null ? null : base64Encode(customIconBytes!),
        customIconFileName: customIconFileName,
        fields: [
          for (final field in fields)
            TemplateFieldSnapshot(
              id: field.id,
              label: field.id == fieldIdOverride
                  ? fieldLabelOverride ?? field.label.text
                  : field.label.text,
              type: field.type,
            ),
        ],
      );

  void rememberCurrentAction() {
    rememberSnapshot(currentSnapshot());
  }

  void rememberNameChange(String value) {
    if (value == observedName) return;
    rememberSnapshot(currentSnapshot(nameOverride: observedName));
    observedName = value;
  }

  void rememberFieldLabelChange(String fieldId, String value) {
    final previous = observedFieldLabels[fieldId] ?? '';
    if (value == previous) return;
    rememberSnapshot(
      currentSnapshot(fieldIdOverride: fieldId, fieldLabelOverride: previous),
    );
    observedFieldLabels[fieldId] = value;
  }

  void rememberSnapshot(TemplateEditorSnapshot snapshot) {
    if (undoHistory.isNotEmpty &&
        undoHistory.last.signature == snapshot.signature) {
      return;
    }
    setState(() {
      undoHistory.add(snapshot);
      if (undoHistory.length > 200) undoHistory.removeAt(0);
    });
  }

  void undoLastAction() {
    if (undoHistory.isEmpty) return;
    final snapshot = undoHistory.removeLast();
    setState(() {
      name.text = snapshot.name;
      iconId = snapshot.iconId;
      colorId = snapshot.colorId;
      categoryPath = snapshot.categoryPath;
      spbColor = snapshot.spbColor;
      customIconBytes = snapshot.customIconBase64 == null
          ? null
          : base64Decode(snapshot.customIconBase64!);
      customIconFileName = snapshot.customIconFileName;
      for (final field in fields) {
        field.dispose();
      }
      fields
        ..clear()
        ..addAll(
          snapshot.fields.map(
            (field) => TemplateFieldDraft(
              FieldDefinition(
                id: field.id,
                label: field.label,
                type: field.type,
                secret: fieldTypeIsSecret(field.type),
              ),
            ),
          ),
        );
      observedName = snapshot.name;
      observedFieldLabels
        ..clear()
        ..addEntries(
          snapshot.fields.map((field) => MapEntry(field.id, field.label)),
        );
    });
  }

  void changeIcon(String selectedIconId) {
    if (selectedIconId == iconId) return;
    rememberCurrentAction();
    setState(() {
      iconId = selectedIconId;
      customIconBytes = null;
      customIconFileName = null;
    });
  }

  Widget templateBoundIcon({
    double dimension = 112,
    double iconSize = 112 * WorkspaceGeometry.framedIconScale,
    bool scaleOriginalToFit = true,
  }) {
    return IconEditorTarget(
      onSelected: changeIcon,
      onImage: applyImportedCustomIcon,
      child: Container(
        key: const Key('templateBoundIcon'),
        width: dimension,
        height: dimension,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: skinFrameFill(context),
          border: skinFrameBorder(context),
          borderRadius: BorderRadius.circular(skinFrameRadius(context, 5)),
          boxShadow: skinFrameShadow(context),
        ),
        child: customIconBytes == null
            ? templateIconWidget(
                iconId,
                size: iconSize,
                color: editorPictogramColor,
                scaleOriginalToFit: scaleOriginalToFit,
              )
            : Image.memory(
                customIconBytes!,
                width: iconSize,
                height: iconSize,
                fit: BoxFit.contain,
                filterQuality: FilterQuality.medium,
              ),
      ),
    );
  }

  Future<void> pickPictogram() async {
    final picked = await showIconPickerDialog(
      context,
      iconId,
      fullScreenOnNarrow: defaultTargetPlatform == TargetPlatform.android ||
          isDesktopTargetPlatform,
    );
    if (picked != null && mounted) changeIcon(picked);
  }

  Future<void> pickSpbIcon() async {
    final picked = await showSpbOriginalIconPickerDialog(
      context,
      iconId,
      fullScreenOnNarrow: defaultTargetPlatform == TargetPlatform.android ||
          isDesktopTargetPlatform,
    );
    if (picked != null && mounted) changeIcon(picked);
  }

  Future<void> pickBrandIcon() async {
    final picked = await showBrandIconPickerDialog(
      context,
      fullScreenOnNarrow: defaultTargetPlatform == TargetPlatform.android ||
          isDesktopTargetPlatform,
    );
    if (picked == null || !mounted) return;
    final bytes = brandIconPngs[picked];
    if (bytes == null) return;
    applyCustomIcon(bytes, picked.split('/').last);
  }

  Future<void> pickThirdPartyIcon() async {
    final android = defaultTargetPlatform == TargetPlatform.android;
    final matchCardPicker = android || isDesktopTargetPlatform;
    final picked = await showThirdPartyIconPickerDialog(
      context,
      fullScreenOnNarrow: matchCardPicker,
      hideSearch: matchCardPicker,
    );
    if (picked == null || !mounted) return;
    final bytes = thirdPartyIconPngs[picked];
    if (bytes == null) return;
    applyCustomIcon(bytes, picked.split('/').last);
  }

  Future<void> pickCustomIconFile() async {
    final picked = await pickUserIconFile(context);
    if (picked == null || !mounted) return;
    await applyImportedCustomIcon(picked.bytes, picked.fileName);
  }

  Future<void> applyImportedCustomIcon(
    Uint8List pngBytes,
    String fileName,
  ) async {
    final registration = await registerUserThirdPartyIconWithFeedback(
      context,
      pngBytes,
      fileName,
    );
    if (registration == null || !mounted) return;
    applyCustomIcon(registration.bytes, registration.fileName);
  }

  void applyCustomIcon(Uint8List pngBytes, String fileName) {
    rememberCurrentAction();
    setState(() {
      iconId = SpbWalletDatabase.makeId();
      customIconBytes = pngBytes;
      customIconFileName = fileName;
    });
  }

  void saveTemplate({bool updateCurrent = false}) {
    final value = buildDraft(updateCurrent: updateCurrent);
    if (value != null) Navigator.pop(context, value);
  }

  CardTemplate? buildDraft({bool updateCurrent = false}) {
    if (name.text.trim().isEmpty) {
      setState(() => invalidName = true);
      return null;
    }
    return CardTemplate(
      id: widget.fromCard && updateCurrent
          ? widget.cardSourceTemplate!.id
          : widget.initial?.id ?? makeId('tpl'),
      name: name.text.trim().isEmpty ? 'Новый шаблон' : name.text.trim(),
      iconId: iconId,
      colorId: colorId,
      categoryPath: categoryPath,
      spbColor: spbColor,
      builtIn: widget.initial?.builtIn ?? false,
      embeddedIconBase64:
          customIconBytes == null ? null : base64Encode(customIconBytes!),
      iconFileName: customIconFileName,
      fields: fields.map((field) => field.toField()).toList(),
    );
  }
}

/// Colours of the Retro skin, used by the Light and Dark icon frames.
final retroIconFrameTheme = ThemeData(
  useMaterial3: true,
  colorScheme: ColorScheme.fromSeed(
    seedColor: const Color(0xff2d6f73),
    brightness: Brightness.light,
  ),
);

/// Border and corner of the icon workspace frames.
const managedIconFrameGrey = Color(0xff9e9e9e);
const managedIconFrameRadius = 6.0;

Color invertedColor(Color color) => Color.from(
      alpha: color.a,
      red: 1 - color.r,
      green: 1 - color.g,
      blue: 1 - color.b,
    );

Widget managedCatalogIconFrame(
  BuildContext context,
  String id, {
  required bool selected,
  required Color baseColor,
  Key? key,
  Key? contentKey,
  bool skinFrames = false,
  double contentSize = WorkspaceGeometry.iconBrowserContent,
}) {
  final skinTheme = Theme.of(context);
  final modern = !WalletSkinTokens.of(context).isRetro;
  // The "Иконки" workspace frames icons as Retro does in every skin: Light
  // with the Retro colours, Dark with them inverted (owner decision).
  final retroFrames = !modern || skinFrames;
  final theme = modern && skinFrames ? retroIconFrameTheme : skinTheme;
  final dark = modern && skinFrames && skinTheme.brightness == Brightness.dark;
  Color frameColor(Color color) => dark ? invertedColor(color) : color;
  final bytes = brandIconPngs[id] ?? thirdPartyIconPngs[id];
  final preferred =
      spbIconIdForDrawableDirectory(id, managedSpbPreviewDrawableDirectory);
  final preview = spbPackedIconBytes(preferred) != null ? preferred : id;
  // Elsewhere Light and Dark show the icon on the window background; only
  // the selected icon gets a frame.
  return DecoratedBox(
      key: key,
      decoration: !retroFrames
          ? BoxDecoration(
              border: Border.all(
                  color:
                      selected ? theme.colorScheme.primary : Colors.transparent,
                  width: 2),
              borderRadius: BorderRadius.circular(8))
          : skinFrames
              // Workspace frames in every skin: grey, with a 25 % thinner line
              // and a 25 % smaller corner radius than the picker frames.
              ? BoxDecoration(
                  color: frameColor(selected
                      ? theme.colorScheme.primaryContainer
                      : baseColor),
                  border: Border.all(
                      color: frameColor(selected
                          ? theme.colorScheme.primary
                          : managedIconFrameGrey),
                      width: 0.75),
                  borderRadius: BorderRadius.circular(managedIconFrameRadius))
              : BoxDecoration(
                  color: frameColor(selected
                      ? theme.colorScheme.primaryContainer
                      : baseColor),
                  border: Border.all(
                      color: frameColor(selected
                          ? theme.colorScheme.primary
                          : theme.dividerColor)),
                  borderRadius: BorderRadius.circular(8)),
      child: Center(
          child: SizedBox.square(
              key: contentKey,
              dimension: contentSize,
              child: bytes != null
                  ? Image.memory(bytes,
                      fit: BoxFit.contain, filterQuality: FilterQuality.medium)
                  : templateIconWidget(preview,
                      size: contentSize,
                      color: const Color(0xff6f7f89),
                      scaleOriginalToFit: true))));
}

class IconEditorTarget extends StatelessWidget {
  const IconEditorTarget(
      {required this.child,
      required this.onImage,
      required this.onSelected,
      super.key});
  final Widget child;
  final FutureOr<void> Function(Uint8List, String) onImage;
  final ValueChanged<String> onSelected;

  Future<void> openMenu(BuildContext context, Offset position) async {
    try {
      await loadManagedIconLibrary();
      if (!context.mounted) return;
      final action = await showSkinMenu<String>(
          context: context,
          position: RelativeRect.fromSize(
              Rect.fromLTWH(position.dx, position.dy, 0, 0),
              MediaQuery.sizeOf(context)),
          items: [
            const PopupMenuItem(
                value: 'paste',
                child: ContextMenuLabel('Вставить', icon: Icons.content_paste)),
            const PopupMenuItem(
                value: 'file',
                child: ContextMenuLabel('Выбрать файл',
                    icon: Icons.file_open_outlined)),
            for (final folder in IconCatalogKind.values)
              PopupMenuItem(
                  value: folder.storageKey,
                  child: ObjectSelectionMenuLabel(folder.label,
                      key: ValueKey('iconEditorFolder-${folder.storageKey}'),
                      image: iconCatalogFolderImage(folder, 24))),
          ]);
      if (action == null || !context.mounted) return;
      if (action == 'file') {
        final file = await pickUserIconFile(context);
        if (file != null && context.mounted) {
          await onImage(file.bytes, file.fileName);
        }
      } else if (action == 'paste') {
        final bytes =
            await windowChannel.invokeMethod<Uint8List>('readClipboardImage');
        if (!context.mounted) return;
        if (bytes == null || bytes.isEmpty) {
          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
              content: Text('В буфере обмена нет изображения.')));
          return;
        }
        final decoded = decodeUserIconImage(bytes);
        if (decoded == null) {
          throw const FormatException('Формат изображения не поддерживается');
        }
        await onImage(normalizeUserIconPng(decoded), 'clipboard.png');
      } else {
        final folder = iconCatalogKindFromStorageKey(action);
        if (folder == null) return;
        final id = await showManagedIconSelection(context, folder);
        if (id == null || !context.mounted) return;
        final bytes = brandIconPngs[id] ?? thirdPartyIconPngs[id];
        if (bytes != null) {
          await onImage(bytes, id.split('/').last);
        } else {
          onSelected(id);
        }
      }
    } catch (error) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('Не удалось выбрать иконку: $error')));
      }
    }
  }

  @override
  Widget build(BuildContext context) => GestureDetector(
        behavior: HitTestBehavior.opaque,
        onSecondaryTapDown: (details) =>
            openMenu(context, details.globalPosition),
        onLongPressStart: (details) =>
            openMenu(context, details.globalPosition),
        child: ExternalImageDropTarget(onImage: onImage, child: child),
      );
}

Future<String?> showManagedIconSelection(
    BuildContext context, IconCatalogKind folder) {
  final workspace = activeGlobalRectForKey(iconPickerWorkspaceKey);
  return showDialog<String>(
      context: context,
      useSafeArea: false,
      builder: (_) =>
          ManagedIconSelectionDialog(folder: folder, workspace: workspace));
}

class ManagedIconSelectionDialog extends StatefulWidget {
  const ManagedIconSelectionDialog(
      {required this.folder, this.workspace, super.key});
  final IconCatalogKind folder;
  final Rect? workspace;
  @override
  State<ManagedIconSelectionDialog> createState() =>
      _ManagedIconSelectionDialogState();
}

class _ManagedIconSelectionDialogState
    extends State<ManagedIconSelectionDialog> {
  final controller = ScrollController();
  String? selected;
  String query = '';
  @override
  void dispose() {
    controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    return LayoutBuilder(builder: (context, constraints) {
      final size = Size(constraints.maxWidth, constraints.maxHeight);
      final rect = size.width < 700 ? null : widget.workspace;
      final icons = managedIconIdsFor(widget.folder)
          .where((id) => id.toLowerCase().contains(query.toLowerCase()))
          .toList()
        ..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
      final left = (rect?.left ?? 0.0).clamp(0.0, size.width);
      final top = (rect?.top ?? media.padding.top).clamp(0.0, size.height);
      return Stack(children: [
        Positioned(
          left: left,
          top: top,
          width: min(rect?.width ?? size.width, size.width - left),
          height: max(
              0.0,
              min(rect?.height ?? size.height - top - media.padding.bottom,
                  size.height - top - media.viewInsets.bottom)),
          child: Material(
              color: skinDialogBackground(context),
              elevation: 24,
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Padding(
                        padding: const EdgeInsets.all(8),
                        child: Text(widget.folder.label)),
                    Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        child: TextField(
                            decoration: const InputDecoration(
                                hintText: 'Поиск', isDense: true),
                            onChanged: (value) =>
                                setState(() => query = value))),
                    Expanded(
                        child: icons.isEmpty
                            ? const Center(
                                child: Text('В этой папке пока нет иконок.'))
                            : Scrollbar(
                                controller: controller,
                                thumbVisibility: true,
                                child: GridView.builder(
                                    controller: controller,
                                    padding: const EdgeInsets.only(
                                        right: WorkspaceGeometry.treeScrollbar),
                                    gridDelegate: const WorkspaceGridDelegate
                                        .iconBrowser(),
                                    itemCount: icons.length,
                                    itemBuilder: (context, index) {
                                      final id = icons[index];
                                      return InkWell(
                                        key: ValueKey('selectManagedIcon-$id'),
                                        onTap: () =>
                                            setState(() => selected = id),
                                        child: managedCatalogIconFrame(
                                            context, id,
                                            selected: selected == id,
                                            baseColor: widget.folder ==
                                                        IconCatalogKind
                                                            .brands ||
                                                    widget.folder ==
                                                        IconCatalogKind
                                                            .thirdParty
                                                ? Colors.white
                                                : Theme.of(context)
                                                    .colorScheme
                                                    .surface),
                                      );
                                    }))),
                    Row(mainAxisAlignment: MainAxisAlignment.end, children: [
                      Opacity(
                        opacity: selected == null ? 0.55 : 1,
                        child: SpbGradientActionButton(
                          key: const Key('confirmIconSelection'),
                          icon: Icons.check,
                          tooltip: 'Выбрать',
                          colors: const [
                            Color(0xff5bc96d),
                            Color(0xff08772f),
                          ],
                          onTap: () {
                            final selectedIcon = selected;
                            if (selectedIcon != null) {
                              Navigator.pop(context, selectedIcon);
                            }
                          },
                        ),
                      ),
                      SpbGradientActionButton(
                          key: const Key('cancelIconSelection'),
                          icon: Icons.close,
                          tooltip: 'Отмена',
                          colors: const [Color(0xffff5a5f), Color(0xffa90000)],
                          onTap: () => Navigator.pop(context)),
                    ]),
                  ])),
        )
      ]);
    });
  }
}

class ColorPicker extends StatelessWidget {
  const ColorPicker({
    required this.value,
    required this.onChanged,
    this.label = 'Цвет карточки',
    this.keyPrefix = 'cardColor',
    this.showLabel = true,
    this.stretch = false,
    super.key,
  });

  final String value;
  final ValueChanged<String> onChanged;
  final String label;
  final String keyPrefix;
  final bool showLabel;
  final bool stretch;

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (showLabel) ...[Text(label), const SizedBox(height: 5)],
        if (stretch)
          Row(
            children: [
              for (var index = 0;
                  index < templateColorPalette.length;
                  index++) ...[
                if (index > 0) const SizedBox(width: 5),
                Expanded(
                    child: colorButton(context, templateColorPalette[index])),
              ],
            ],
          )
        else
          Wrap(
            spacing: 5,
            runSpacing: 5,
            children: [
              for (final color in templateColorPalette)
                SizedBox(width: 30, child: colorButton(context, color)),
            ],
          ),
      ],
    );
  }

  Widget colorButton(BuildContext context, PaletteColor color) {
    return Tooltip(
      message: color.label,
      child: InkWell(
        onTap: () => onChanged(color.id),
        borderRadius: BorderRadius.circular(4),
        child: Container(
          key: ValueKey('$keyPrefix-${color.id}'),
          height: 27,
          decoration: BoxDecoration(
            color: swatchColor(context, color),
            border: Border.all(
              color: swatchBorder(context, color.id == value),
              width: color.id == value ? 2.5 : 1,
            ),
            borderRadius: BorderRadius.circular(4),
            boxShadow: const [
              BoxShadow(
                color: Color(0x1f000000),
                offset: Offset(1, 1),
                blurRadius: 2,
              ),
            ],
          ),
          child: color.id == value
              ? Icon(Icons.check,
                  size: 17,
                  color: color.id == 'template_white' ? Colors.black : null)
              : null,
        ),
      ),
    );
  }
}
