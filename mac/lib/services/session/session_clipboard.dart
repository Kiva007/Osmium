import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:path_provider/path_provider.dart';

import '../engine/platform_bridge.dart';
import 'aux_channel.dart';

class SessionClipboard {
  SessionClipboard({
    required this._platform,
    required this._channel,
    required this._canShare,
    required this._canWatch,
    this._host = false,
  }) {
    _timer = Timer.periodic(const Duration(milliseconds: 250), (_) => _poll());
  }

  final PlatformBridge _platform;
  final AuxTransferChannel _channel;
  final bool Function() _canShare;
  final bool Function() _canWatch;
  final bool _host;
  Timer? _timer;
  int? _revision;
  bool _polling = false;

  bool get _active => _timer != null && _canShare();

  Future<void> _poll() async {
    if (!_active ||
        ((_host || !_channel.canSendClipboard) &&
            !_channel.canAutomaticallySendFile)) {
      _revision = null;
      return;
    }
    if (_polling || !_canWatch()) return;
    _polling = true;
    try {
      final snapshot = await _platform.readSessionClipboard(
        previousRevision: _revision,
        includeTextAndImage: !_host && _channel.canSendClipboard,
        includeFiles: _channel.canAutomaticallySendFile,
      );
      if (!_active || !_canWatch() || snapshot == null) return;
      _revision = snapshot['revision'] as int?;
      final paths = (snapshot['paths'] as List?)?.whereType<String>().toList();
      if (paths != null && paths.isNotEmpty && _channel.canSendFile) {
        final documents = await getApplicationDocumentsDirectory();
        final staging =
            '${await documents.resolveSymbolicLinks()}/OsmiumReceived/';
        for (final path in paths) {
          if ((await File(path).resolveSymbolicLinks()).startsWith(staging)) {
            return;
          }
        }
        if (_active && _canWatch()) await _channel.sendFiles(paths);
      } else {
        _sendContent(snapshot);
      }
    } on Exception {
      // A copied file can disappear before the transfer starts.
    } finally {
      _polling = false;
    }
  }

  Future<bool> push() async {
    if (!_active || !_channel.canSendClipboard) return false;
    final snapshot = await _platform.readSessionClipboard(manual: true);
    if (!_active || snapshot == null) return false;
    _revision = snapshot['revision'] as int?;
    return _sendContent(snapshot);
  }

  bool _sendContent(Map<Object?, Object?> snapshot) {
    if (!_channel.canSendClipboard) return false;
    final text = snapshot['text'];
    final bmp = snapshot['bmp'];
    if (text is String) return _channel.sendClipboardText(text);
    if (bmp is Uint8List) return _channel.sendClipboardBmp(bmp);
    return false;
  }

  void dispose() {
    _timer?.cancel();
    _timer = null;
  }
}
