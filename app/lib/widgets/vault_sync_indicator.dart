import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// Tracks the original document while the password screen is visible. Mobile
/// platforms open a working copy, so polling the cache would miss updates.
class VaultSyncIndicator extends StatefulWidget {
  const VaultSyncIndicator({
    required this.path,
    required this.uri,
    required this.preparing,
    required this.channel,
    super.key,
  });

  final String? path;
  final String? uri;
  final bool preparing;
  final MethodChannel channel;

  @override
  State<VaultSyncIndicator> createState() => _VaultSyncIndicatorState();
}

class _VaultSyncIndicatorState extends State<VaultSyncIndicator>
    with WidgetsBindingObserver {
  Timer? _timer;
  bool _reading = false;
  bool _partial = false;
  bool _changed = false;
  int? _modifiedAt;
  int? _size;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _startChecking();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _startChecking();
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached) {
      _timer?.cancel();
      _timer = null;
    }
  }

  void _startChecking() {
    if (widget.path == null && widget.uri == null) return;
    unawaited(_check());
    _timer ??= Timer.periodic(
      const Duration(seconds: 2),
      (_) => unawaited(_check()),
    );
  }

  Future<({int? modifiedAt, int? size, bool partial})?> _readSource() async {
    final uri = widget.uri;
    if (uri != null) {
      final status = await widget.channel.invokeMapMethod<String, Object?>(
        'getVaultSourceStatus',
        {'uri': uri},
      );
      if (status == null) return null;
      return (
        modifiedAt: status['modifiedAt'] as int?,
        size: status['size'] as int?,
        partial: status['partial'] == true,
      );
    }
    final path = widget.path;
    if (path == null) return null;
    final stat = await File(path).stat();
    if (stat.type != FileSystemEntityType.file) return null;
    return (
      modifiedAt: stat.modified.millisecondsSinceEpoch,
      size: stat.size,
      partial: false,
    );
  }

  Future<void> _check() async {
    if (_reading || widget.preparing) return;
    _reading = true;
    try {
      final source = await _readSource();
      if (!mounted) return;
      final partial = source?.partial ?? false;
      var changed = _changed;
      if (source != null && !partial) {
        final modifiedAt = source.modifiedAt;
        final size = source.size;
        changed |= (modifiedAt != null &&
                _modifiedAt != null &&
                modifiedAt != _modifiedAt) ||
            (size != null && _size != null && size != _size);
        _modifiedAt ??= modifiedAt;
        _size ??= size;
      }
      _update(partial: partial, changed: changed);
    } on PlatformException {
      _update(partial: false, changed: _changed);
    } on MissingPluginException {
      // A provider with no status API cannot report an active transfer.
      _update(partial: false, changed: _changed);
    } on FileSystemException {
      _update(partial: false, changed: _changed);
    } finally {
      _reading = false;
    }
  }

  void _update({required bool partial, required bool changed}) {
    if (!mounted || (partial == _partial && changed == _changed)) return;
    setState(() {
      _partial = partial;
      _changed = changed;
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final String label;
    if (widget.preparing) {
      label = 'Подготовка файла базы';
    } else if (_partial) {
      label = 'База загружается или ещё не загружена полностью';
    } else if (_changed) {
      label = 'Файл базы изменился. Выберите его заново для обновления';
    } else {
      label = 'Обновление базы не обнаружено';
    }
    return Tooltip(
      message: label,
      child: Icon(
        Icons.circle,
        key: const Key('vaultSyncIndicator'),
        size: 10,
        color: widget.preparing || _partial || _changed
            ? const Color(0xffe53935)
            : Theme.of(context).disabledColor,
      ),
    );
  }
}
