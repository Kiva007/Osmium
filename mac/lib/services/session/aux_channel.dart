import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path_provider/path_provider.dart';

import '../../core/models/osmium_settings.dart' show FileTransferDirection;
import 'clipboard_image.dart';

enum AuxTransferType {
  clipboardText(1),
  clipboardImage(2),
  fileBatch(3),
  desktopWallpaper(4);

  const AuxTransferType(this.wireValue);
  final int wireValue;

  static AuxTransferType? fromWire(int v) => switch (v) {
    1 => AuxTransferType.clipboardText,
    2 => AuxTransferType.clipboardImage,
    3 => AuxTransferType.fileBatch,
    4 => AuxTransferType.desktopWallpaper,
    _ => null,
  };
}

class AuxTransferProgressEvent {
  const AuxTransferProgressEvent({
    required this.isOutgoing,
    required this.type,
    required this.summaryName,
    required this.transferredBytes,
    required this.totalBytes,
    required this.completed,
    this.failed = false,
    this.message = '',
  });

  final bool isOutgoing;
  final AuxTransferType type;
  final String summaryName;
  final int transferredBytes;
  final int totalBytes;
  final bool completed;
  final bool failed;
  final String message;

  double get progress =>
      totalBytes <= 0 ? 0.0 : (transferredBytes / totalBytes).clamp(0.0, 1.0);
}

class _OutgoingTransfer {
  _OutgoingTransfer({
    required this.id,
    required this.type,
    required this.payload,
    required this.itemCount,
    required this.summaryName,
    required this.totalChunks,
  }) : createdMs = DateTime.now().millisecondsSinceEpoch,
       lastActivityMs = DateTime.now().millisecondsSinceEpoch;

  final int id;
  final AuxTransferType type;
  final Uint8List payload;
  final int itemCount;
  final String summaryName;
  final int totalChunks;

  bool startAccepted = false;
  int baseSeq = 0;
  int nextSendSeq = 0;
  int createdMs;
  int lastStartSendMs = 0;
  int lastActivityMs;
  final Map<int, int> inFlightLastSentMs = {};
  final Set<int> acked = {};
}

class _IncomingTransfer {
  _IncomingTransfer({
    required this.id,
    required this.type,
    required this.totalBytes,
    required this.totalChunks,
    required this.itemCount,
    required this.summaryName,
  }) : lastActivityMs = DateTime.now().millisecondsSinceEpoch;

  final int id;
  final AuxTransferType type;
  final int totalBytes;
  final int totalChunks;
  final int itemCount;
  final String summaryName;

  int baseSeq = 0;
  int receivedBytes = 0;
  int lastActivityMs;
  int lastAckSentMs = 0;
  bool ackDirty = false;
  int chunksSinceAck = 0;
  final Map<int, Uint8List> outOfOrder = {};
  final BytesBuilder assembled = BytesBuilder(copy: false);
}

class AuxTransferChannel {
  AuxTransferChannel({
    required bool Function(Uint8List data) sendRaw,
    bool reliableUnderlyingTransport = false,
    bool isHost = false,
  }) : _isHost = isHost,
       _nextId = isHost ? 2 : 1,
       _startRetransmitMs = reliableUnderlyingTransport ? 600 : 200,
       _chunkRetransmitMs = reliableUnderlyingTransport ? 600 : 140,
       _maxBurst = reliableUnderlyingTransport ? 20 : 10 {
    _sendRaw = sendRaw;
    _pumpTimer = Timer.periodic(
      const Duration(milliseconds: 20),
      (_) => _pump(),
    );
  }

  static const int _kindFeatureConfig = 1;
  static const int _kindFeatureConfigAck = 2;
  static const int _kindTransferStart = 10;
  static const int _kindTransferStartAck = 11;
  static const int _kindTransferChunk = 12;
  static const int _kindTransferAck = 13;
  static const int _kindTransferCancel = 14;

  static const int _chunkSize = 1160;
  static const int _windowSize = 48;

  static final List<int> _crc32Table = _buildCrc32Table();

  late final bool Function(Uint8List data) _sendRaw;
  final int _startRetransmitMs;
  final int _chunkRetransmitMs;
  final int _maxBurst;
  Timer? _pumpTimer;
  final bool _isHost;
  int _nextId;
  int _configSeq = 0;
  int _lastPeerConfigSeq = -1;
  Uint8List? _featureConfig;
  int _nextConfigSendMs = 0;
  bool? _hostAllowsFiles;
  bool _peerClipboard = false;
  bool _peerFiles = false;
  FileTransferDirection _fileDirection = FileTransferDirection.bidirectional;
  int _peerMaxFileBytes = 0;
  int _peerMaxClipBytes = 0;

  bool get canSendClipboard =>
      _clipboardEnabled && (!_isHost || _peerClipboard);
  bool get canSendFile =>
      !_disposed &&
      _fileEnabled &&
      (_isHost
          ? _peerFiles &&
                _fileDirection != FileTransferDirection.controllerToHost
          : _hostAllowsFiles != false &&
                _fileDirection != FileTransferDirection.hostToController);
  bool get canAutomaticallySendFile =>
      canSendFile && (_isHost || _hostAllowsFiles == true);
  bool get _canReceiveFile =>
      _fileEnabled &&
      (_isHost
          ? _peerFiles &&
                _fileDirection != FileTransferDirection.hostToController
          : _fileDirection != FileTransferDirection.controllerToHost);
  bool _clipboardEnabled = false;
  bool _fileEnabled = false;
  int _maxFileBytes = 512 * 1024 * 1024;
  int _maxClipBytes = 16 * 1024 * 1024;
  bool _disposed = false;

  final Map<int, _OutgoingTransfer> _outgoing = {};
  final Map<int, _IncomingTransfer> _incoming = {};
  final Map<int, (int, int)> _finished = {};

  final _clipboardImageCtrl = StreamController<Uint8List>.broadcast();
  Stream<Uint8List> get clipboardImageStream => _clipboardImageCtrl.stream;
  final _clipboardTextCtrl = StreamController<String>.broadcast();
  final _filesReceivedCtrl = StreamController<List<String>>.broadcast();
  final _desktopWallpaperCtrl = StreamController<Uint8List>.broadcast();
  final _progressCtrl = StreamController<AuxTransferProgressEvent>.broadcast();

  Stream<String> get clipboardTextStream => _clipboardTextCtrl.stream;
  Stream<List<String>> get filesReceivedStream => _filesReceivedCtrl.stream;
  Stream<Uint8List> get desktopWallpaperStream => _desktopWallpaperCtrl.stream;
  Stream<AuxTransferProgressEvent> get progressStream => _progressCtrl.stream;

  void sendFeatureConfig({
    required bool sharedClipboard,
    required bool fileTransfer,
    FileTransferDirection direction = FileTransferDirection.bidirectional,
    int maxFileMb = 512,
    int maxClipMb = 16,
  }) {
    if (_disposed) return;
    _clipboardEnabled = sharedClipboard;
    _fileEnabled = fileTransfer;
    if (!_isHost) _fileDirection = direction;
    _maxFileBytes = maxFileMb.clamp(1, 8192) * 1024 * 1024;
    _maxClipBytes = maxClipMb.clamp(1, 64) * 1024 * 1024;
    _pruneTransfers();
    if (_isHost) return;
    _configSeq++;
    final bd = ByteData(12);
    bd.setUint8(0, _kindFeatureConfig);
    bd.setUint32(1, _configSeq, Endian.little);
    bd.setUint8(5, sharedClipboard ? 1 : 0);
    bd.setUint8(6, fileTransfer ? 1 : 0);
    bd.setUint8(7, direction.index);
    bd.setUint16(8, maxFileMb.clamp(1, 8192), Endian.little);
    bd.setUint16(10, maxClipMb.clamp(1, 64), Endian.little);
    _featureConfig = bd.buffer.asUint8List();
    _sendFeatureConfig(DateTime.now().millisecondsSinceEpoch, 500);
  }

  void _pruneTransfers() {
    bool allowed(AuxTransferType type, bool filesAllowed) => switch (type) {
      AuxTransferType.clipboardText ||
      AuxTransferType.clipboardImage => canSendClipboard,
      AuxTransferType.fileBatch => filesAllowed,
      AuxTransferType.desktopWallpaper => true,
    };
    _incoming.removeWhere(
      (_, transfer) => !allowed(transfer.type, _canReceiveFile),
    );
    _outgoing.removeWhere(
      (_, transfer) => !allowed(transfer.type, canSendFile),
    );
  }

  void _sendFeatureConfig(int now, int interval) {
    _nextConfigSendMs = now + interval;
    _sendRaw(_featureConfig!);
  }

  bool sendClipboardText(String text) {
    if (_disposed || !canSendClipboard || text.isEmpty) return false;
    final bytes = Uint8List.fromList(utf8.encode(text));
    if (bytes.length > _maxClipBytes ||
        (_isHost && bytes.length > _peerMaxClipBytes)) {
      return false;
    }
    _startOutgoing(AuxTransferType.clipboardText, bytes, 1, 'clipboard.txt');
    return true;
  }

  bool sendClipboardBmp(Uint8List bmp) {
    if (_disposed || !canSendClipboard) return false;
    final bytes = encodeClipboardBmp(bmp);
    if (bytes == null ||
        bytes.length > _maxClipBytes ||
        (_isHost && bytes.length > _peerMaxClipBytes)) {
      return false;
    }
    _startOutgoing(AuxTransferType.clipboardImage, bytes, 1, 'Image');
    return true;
  }

  Future<void> sendFile(File file) => sendFiles([file.path]);

  Future<void> sendFiles(List<String> paths) async {
    if (_disposed || !canSendFile || paths.isEmpty) return;
    int limit() => _isHost && _peerMaxFileBytes < _maxFileBytes
        ? _peerMaxFileBytes
        : _maxFileBytes;
    final roots = <String>[];
    final names = <String>{};
    final entries = <Map<String, Object>>[];
    final files = <(File, int)>[];
    var total = 0;

    Future<void> add(String path, String relative, int depth) async {
      if (_disposed || !canSendFile) return;
      if (entries.length >= 10000 || depth > 32) {
        throw const FileSystemException('文件夹包含的项目过多');
      }
      final type = await FileSystemEntity.type(path, followLinks: false);
      if (type != FileSystemEntityType.directory &&
          type != FileSystemEntityType.file) {
        return;
      }
      if (!names.add(relative.toLowerCase())) {
        throw const FileSystemException('文件名重复');
      }
      final isDir = type == FileSystemEntityType.directory;
      final size = isDir ? 0 : await File(path).length();
      total += size;
      if (total > limit()) throw const FileSystemException('文件过大');
      entries.add({'rel': relative, 'size': size, 'dir': isDir});
      if (isDir) {
        await for (final file in Directory(path).list(followLinks: false)) {
          await add(file.path, '$relative/${_baseName(file.path)}', depth + 1);
          if (_disposed || !canSendFile) break;
        }
      } else {
        files.add((File(path), size));
      }
    }

    for (final path in paths) {
      final name = _baseName(path);
      final before = entries.length;
      await add(path, name, 0);
      if (entries.length > before) roots.add(name);
    }
    if (_disposed || !canSendFile || roots.isEmpty) return;
    final manifest = utf8.encode(
      jsonEncode({'roots': roots, 'items': entries}),
    );
    final header = ByteData(4)..setUint32(0, manifest.length, Endian.little);
    if (4 + manifest.length + total > limit()) {
      throw const FileSystemException('文件过大');
    }
    final builder = BytesBuilder(copy: false)
      ..add(header.buffer.asUint8List())
      ..add(manifest);
    for (final (file, length) in files) {
      if (_disposed || !canSendFile) return;
      if (await FileSystemEntity.type(file.path, followLinks: false) !=
              FileSystemEntityType.file ||
          await file.length() != length) {
        throw const FileSystemException('文件在传输前发生变化');
      }
      final bytes = await file
          .openRead(0, length)
          .fold(BytesBuilder(copy: false), (b, chunk) => b..add(chunk));
      if (bytes.length != length) throw const FileSystemException('文件在传输前发生变化');
      builder.add(bytes.takeBytes());
    }
    if (_disposed || !canSendFile || builder.length > limit()) return;
    _startOutgoing(
      AuxTransferType.fileBatch,
      builder.takeBytes(),
      roots.length,
      roots.length == 1 ? roots.single : '${roots.length} 个项目',
    );
  }

  static String _baseName(String path) => _safeRelativePath(
    path
        .replaceAll('\\', '/')
        .split('/')
        .lastWhere((part) => part.isNotEmpty, orElse: () => ''),
  );

  void _startOutgoing(
    AuxTransferType type,
    Uint8List payload,
    int itemCount,
    String summary,
  ) {
    final id = _nextId;
    _nextId += 2; // Odd IDs for client/controller
    final totalChunks = payload.isEmpty
        ? 1
        : ((payload.length + _chunkSize - 1) ~/ _chunkSize);
    final tr = _OutgoingTransfer(
      id: id,
      type: type,
      payload: payload,
      itemCount: itemCount,
      summaryName: summary,
      totalChunks: totalChunks,
    );
    _outgoing[id] = tr;
    _sendTransferStart(tr);
    tr.lastStartSendMs = DateTime.now().millisecondsSinceEpoch;

    if (type == AuxTransferType.fileBatch) {
      _progressCtrl.add(
        AuxTransferProgressEvent(
          isOutgoing: true,
          type: type,
          summaryName: summary,
          transferredBytes: 0,
          totalBytes: payload.length,
          completed: false,
        ),
      );
    }
  }

  void handleIncomingPacket(Uint8List data) {
    if (_disposed || data.isEmpty) return;
    final kind = data[0];
    switch (kind) {
      case _kindFeatureConfig:
        if (data.length >= 12) {
          final config = ByteData.sublistView(data);
          final seq = config.getUint32(1, Endian.little);
          if (_isHost && seq > _lastPeerConfigSeq) {
            _lastPeerConfigSeq = seq;
            _peerClipboard = data[5] != 0;
            final direction = FileTransferDirection.values.elementAtOrNull(
              data[7],
            );
            _peerFiles = data[6] != 0 && direction != null;
            _fileDirection = direction ?? FileTransferDirection.bidirectional;
            _peerMaxFileBytes =
                config.getUint16(8, Endian.little) * 1024 * 1024;
            _peerMaxClipBytes =
                config.getUint16(10, Endian.little) * 1024 * 1024;
            _pruneTransfers();
          }
          final ack = ByteData(6)
            ..setUint8(0, _kindFeatureConfigAck)
            ..setUint32(1, seq, Endian.little)
            ..setUint8(5, !_isHost || _fileEnabled ? 1 : 0);
          _sendRaw(ack.buffer.asUint8List());
        }
        break;
      case _kindFeatureConfigAck:
        if (!_isHost &&
            data.length >= 6 &&
            ByteData.sublistView(data).getUint32(1, Endian.little) ==
                _configSeq) {
          _hostAllowsFiles = data[5] != 0;
          _nextConfigSendMs = DateTime.now().millisecondsSinceEpoch + 5000;
          if (!canSendFile) {
            _outgoing.removeWhere(
              (_, tr) => tr.type == AuxTransferType.fileBatch,
            );
          }
        }
        break;
      case _kindTransferStart:
        _handleTransferStart(data);
        break;
      case _kindTransferStartAck:
        _handleTransferStartAck(data);
        break;
      case _kindTransferChunk:
        _handleTransferChunk(data);
        break;
      case _kindTransferAck:
        _handleTransferAck(data);
        break;
      case _kindTransferCancel:
        if (data.length >= 6) {
          final id = ByteData.sublistView(data).getUint32(1, Endian.little);
          final outgoing = _outgoing.remove(id);
          _incoming.remove(id);
          if (outgoing != null && outgoing.type == AuxTransferType.fileBatch) {
            _progressCtrl.add(
              AuxTransferProgressEvent(
                isOutgoing: true,
                type: outgoing.type,
                summaryName: outgoing.summaryName,
                transferredBytes: 0,
                totalBytes: outgoing.payload.length,
                completed: false,
                failed: true,
                message: '接收端未能保存文件',
              ),
            );
          }
        }
        break;
    }
  }

  void _handleTransferStart(Uint8List data) {
    if (data.length < 24) return;
    final bd = ByteData.sublistView(data);
    final id = bd.getUint32(1, Endian.little);
    final type = AuxTransferType.fromWire(data[5]);
    final totalBytes = bd.getInt64(6, Endian.little);
    final totalChunks = bd.getUint32(14, Endian.little);
    final itemCount = bd.getInt32(18, Endian.little);
    final summaryLen = bd.getUint16(22, Endian.little);
    if (type == null || 24 + summaryLen > data.length) {
      _sendStartAck(id, false, 4);
      return;
    }
    if (_finished.containsKey(id)) {
      _sendStartAck(id, true, 0);
      _sendTransferAck(id, _finished[id]!.$1, 0, complete: true);
      return;
    }
    final limit = switch (type) {
      AuxTransferType.desktopWallpaper when !_isHost => 4 * 1024 * 1024,
      AuxTransferType.clipboardText ||
      AuxTransferType.clipboardImage => canSendClipboard ? _maxClipBytes : 0,
      AuxTransferType.fileBatch => _canReceiveFile ? _maxFileBytes : 0,
      _ => 0,
    };
    if (limit == 0) {
      _sendStartAck(id, false, 1);
      return;
    }
    if (totalBytes <= 0 ||
        totalBytes > limit ||
        totalChunks != (totalBytes + _chunkSize - 1) ~/ _chunkSize ||
        (!_incoming.containsKey(id) && _incoming.length >= 3)) {
      _sendStartAck(id, false, 2);
      return;
    }
    final summary = summaryLen > 0
        ? utf8.decode(data.sublist(24, 24 + summaryLen), allowMalformed: true)
        : '';
    _incoming.putIfAbsent(
      id,
      () => _IncomingTransfer(
        id: id,
        type: type,
        totalBytes: totalBytes,
        totalChunks: totalChunks,
        itemCount: itemCount,
        summaryName: summary,
      ),
    );
    _sendStartAck(id, true, 0);
  }

  void _handleTransferStartAck(Uint8List data) {
    if (data.length < 7) return;
    final bd = ByteData.sublistView(data);
    final id = bd.getUint32(1, Endian.little);
    final accepted = data[5] != 0;
    final tr = _outgoing[id];
    if (tr == null) return;
    tr.lastActivityMs = DateTime.now().millisecondsSinceEpoch;
    if (!accepted) {
      _outgoing.remove(id);
      if (tr.type == AuxTransferType.fileBatch) {
        _progressCtrl.add(
          AuxTransferProgressEvent(
            isOutgoing: true,
            type: tr.type,
            summaryName: tr.summaryName,
            transferredBytes: 0,
            totalBytes: tr.payload.length,
            completed: false,
            failed: true,
            message: '主机拒绝接收',
          ),
        );
      }
      return;
    }
    tr.startAccepted = true;
  }

  void _handleTransferChunk(Uint8List data) {
    if (data.length < 14) return;
    final bd = ByteData.sublistView(data);
    final id = bd.getUint32(1, Endian.little);
    final chunkIndex = bd.getUint32(5, Endian.little);
    final expectedCrc = bd.getUint32(9, Endian.little);
    final payload = Uint8List.sublistView(data, 13);
    if (_crc32(payload) != expectedCrc) return;

    final finished = _finished[id];
    if (finished != null) {
      _sendTransferAck(id, finished.$1, 0, complete: true);
      return;
    }
    final inc = _incoming[id];
    if (inc == null ||
        inc.baseSeq == inc.totalChunks ||
        chunkIndex >= inc.totalChunks ||
        payload.length !=
            (inc.totalBytes - chunkIndex * _chunkSize).clamp(0, _chunkSize)) {
      return;
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    inc.lastActivityMs = now;

    if (chunkIndex >= inc.baseSeq && chunkIndex < inc.baseSeq + _windowSize) {
      inc.outOfOrder.putIfAbsent(chunkIndex, () => Uint8List.fromList(payload));
      while (inc.outOfOrder.containsKey(inc.baseSeq)) {
        final next = inc.outOfOrder.remove(inc.baseSeq)!;
        inc.assembled.add(next);
        inc.baseSeq++;
        inc.receivedBytes += next.length;
      }
    }

    inc.ackDirty = true;
    inc.chunksSinceAck++;

    if (inc.baseSeq >= inc.totalChunks) {
      inc.ackDirty = false;
      unawaited(_completeIncoming(inc));
    } else if (inc.chunksSinceAck >= 6 || now - inc.lastAckSentMs >= 25) {
      _sendTransferAck(id, inc.baseSeq, _buildSackMask(inc), complete: false);
      inc.ackDirty = false;
      inc.chunksSinceAck = 0;
      inc.lastAckSentMs = now;
    }
  }

  void _handleTransferAck(Uint8List data) {
    if (data.length < 18) return;
    final bd = ByteData.sublistView(data);
    final id = bd.getUint32(1, Endian.little);
    final baseSeq = bd.getUint32(5, Endian.little);
    final sackLow = bd.getUint32(9, Endian.little);
    final sackHigh = bd.getUint32(13, Endian.little);
    final complete = (data[17] & 0x01) != 0;

    final tr = _outgoing[id];
    if (tr == null) return;
    tr.lastActivityMs = DateTime.now().millisecondsSinceEpoch;
    tr.startAccepted = true;

    if (baseSeq > tr.totalChunks) return;
    if (baseSeq > tr.baseSeq) {
      for (var seq = tr.baseSeq; seq < baseSeq; seq++) {
        tr.inFlightLastSentMs.remove(seq);
        tr.acked.remove(seq);
      }
      tr.baseSeq = baseSeq;
    }

    for (var bit = 0; bit < 32; bit++) {
      if ((sackLow & (1 << bit)) != 0) tr.acked.add(baseSeq + bit);
      if ((sackHigh & (1 << bit)) != 0) tr.acked.add(baseSeq + 32 + bit);
    }

    if (complete || tr.baseSeq >= tr.totalChunks) {
      _outgoing.remove(id);
      if (tr.type == AuxTransferType.fileBatch) {
        _progressCtrl.add(
          AuxTransferProgressEvent(
            isOutgoing: true,
            type: tr.type,
            summaryName: tr.summaryName,
            transferredBytes: tr.payload.length,
            totalBytes: tr.payload.length,
            completed: true,
          ),
        );
      }
    } else if (tr.type == AuxTransferType.fileBatch) {
      _progressCtrl.add(
        AuxTransferProgressEvent(
          isOutgoing: true,
          type: tr.type,
          summaryName: tr.summaryName,
          transferredBytes: (tr.baseSeq * _chunkSize).clamp(
            0,
            tr.payload.length,
          ),
          totalBytes: tr.payload.length,
          completed: false,
        ),
      );
    }
  }

  Future<void> _completeIncoming(_IncomingTransfer inc) async {
    final saved = await _finalizeIncoming(inc);
    if (!_stillReceiving(inc)) return;
    _incoming.remove(inc.id);
    if (!saved) {
      final cancel = ByteData(6)
        ..setUint8(0, _kindTransferCancel)
        ..setUint32(1, inc.id, Endian.little)
        ..setUint8(5, 4); // IoError
      _sendRaw(cancel.buffer.asUint8List());
      return;
    }
    if (_finished.length >= 256) _finished.remove(_finished.keys.first);
    _finished[inc.id] = (
      inc.totalChunks,
      DateTime.now().millisecondsSinceEpoch,
    );
    _sendTransferAck(inc.id, inc.totalChunks, 0, complete: true);
  }

  bool _stillReceiving(_IncomingTransfer inc) =>
      !_disposed && identical(_incoming[inc.id], inc);

  Future<bool> _finalizeIncoming(_IncomingTransfer inc) async {
    final bytes = inc.assembled.takeBytes();
    if (inc.type == AuxTransferType.clipboardText) {
      final text = utf8.decode(bytes, allowMalformed: true);
      if (!_disposed && canSendClipboard && text.isNotEmpty) {
        _clipboardTextCtrl.add(text);
        return true;
      }
    } else if (inc.type == AuxTransferType.clipboardImage) {
      final bmp = decodeClipboardBmp(bytes);
      if (!_disposed && canSendClipboard && bmp != null) {
        _clipboardImageCtrl.add(bmp);
        return true;
      }
    } else if (inc.type == AuxTransferType.desktopWallpaper) {
      if (bytes.isNotEmpty && bytes.length == inc.totalBytes) {
        _desktopWallpaperCtrl.add(bytes);
        return true;
      }
    } else if (inc.type == AuxTransferType.fileBatch && bytes.length >= 4) {
      try {
        final manifestLen = ByteData.sublistView(bytes)
            .getUint32(0, Endian.little);
        if (4 + manifestLen <= bytes.length) {
          final manifest = jsonDecode(
            utf8.decode(bytes.sublist(4, 4 + manifestLen)),
          ) as Map<String, dynamic>;
          final entries = (manifest['items'] ?? manifest['entries']) as List;
          final files = <(String, int, int, bool)>[];
          final names = <String>{};
          var offset = 4 + manifestLen;
          for (final item in entries.cast<Map<String, dynamic>>()) {
            final path = _safeRelativePath(
              (item['rel'] ?? item['relativePath']) as String,
            );
            final size = item['size'] as int;
            final isDir = (item['dir'] ?? item['isDirectory']) == true;
            if (size < 0 ||
                size > bytes.length - offset ||
                (isDir && size != 0) ||
                !names.add(path)) {
              throw const FormatException('Invalid file batch');
            }
            files.add((path, offset, offset + size, isDir));
            offset += size;
          }
          if (offset != bytes.length ||
              files.isEmpty ||
              !_stillReceiving(inc)) {
            return false;
          }
          final dir = await getApplicationDocumentsDirectory();
          if (!_stillReceiving(inc)) return false;
          final outDir = Directory('${dir.path}/OsmiumReceived');
          await outDir.create(recursive: true);
          final batchDir = await outDir.createTemp('Transfer-');
          final savedPaths = <String>{};
          try {
            for (final (path, start, end, isDir) in files) {
              if (!_stillReceiving(inc)) break;
              final output = '${batchDir.path}/$path';
              if (isDir) {
                await Directory(output).create(recursive: true);
              } else {
                final file = File(output);
                await file.parent.create(recursive: true);
                await file.create(exclusive: true);
                await file.writeAsBytes(
                  Uint8List.sublistView(bytes, start, end),
                );
              }
              savedPaths.add('${batchDir.path}/${path.split('/').first}');
            }
          } catch (_) {
            await batchDir.delete(recursive: true);
            rethrow;
          }
          if (!_stillReceiving(inc)) {
            await batchDir.delete(recursive: true);
            return false;
          }
          _filesReceivedCtrl.add(savedPaths.toList());
          _progressCtrl.add(
            AuxTransferProgressEvent(
              isOutgoing: false,
              type: AuxTransferType.fileBatch,
              summaryName: inc.summaryName,
              transferredBytes: inc.totalBytes,
              totalBytes: inc.totalBytes,
              completed: true,
            ),
          );
          return true;
        }
      } on Exception {
        return false;
      } on TypeError {
        return false;
      }
    }
    return false;
  }

  static String _safeRelativePath(String value) {
    final path = value.replaceAll('\\', '/');
    if (path.contains(':') ||
        path.contains('\u0000') ||
        path
            .split('/')
            .any((part) => part.isEmpty || part == '.' || part == '..')) {
      throw const FormatException('Invalid transfer path');
    }
    return path;
  }

  void _pump() {
    if (_disposed) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (_featureConfig != null && now >= _nextConfigSendMs) {
      _sendFeatureConfig(now, _hostAllowsFiles == null ? 500 : 5000);
    }
    _finished.removeWhere((_, completion) => now - completion.$2 >= 20000);
    _incoming.removeWhere((_, tr) => now - tr.lastActivityMs >= 20000);

    final expiredOut = <int>[];
    for (final tr in _outgoing.values) {
      if (!tr.startAccepted) {
        if (now - tr.createdMs >= 8000) {
          expiredOut.add(tr.id);
        } else if (now - tr.lastStartSendMs >= _startRetransmitMs) {
          tr.lastStartSendMs = now;
          _sendTransferStart(tr);
        }
        continue;
      }

      if (now - tr.lastActivityMs >= 18000) {
        expiredOut.add(tr.id);
        continue;
      }

      var burst = 0;
      final winEnd = (tr.baseSeq + _windowSize).clamp(0, tr.totalChunks);

      for (
        var seq = tr.baseSeq;
        seq < tr.nextSendSeq && burst < _maxBurst;
        seq++
      ) {
        if (tr.acked.contains(seq)) continue;
        final last = tr.inFlightLastSentMs[seq] ?? 0;
        if (now - last >= _chunkRetransmitMs) {
          tr.inFlightLastSentMs[seq] = now;
          _sendTransferChunk(tr, seq);
          burst++;
        }
      }

      while (tr.nextSendSeq < winEnd && burst < _maxBurst) {
        final seq = tr.nextSendSeq++;
        tr.inFlightLastSentMs[seq] = now;
        _sendTransferChunk(tr, seq);
        burst++;
      }
    }
    for (final id in expiredOut) {
      final tr = _outgoing.remove(id);
      if (tr?.type != AuxTransferType.fileBatch) continue;
      _progressCtrl.add(
        AuxTransferProgressEvent(
          isOutgoing: true,
          type: tr!.type,
          summaryName: tr.summaryName,
          transferredBytes: 0,
          totalBytes: tr.payload.length,
          completed: false,
          failed: true,
          message: '传输超时',
        ),
      );
    }

    for (final inc in _incoming.values) {
      if (inc.ackDirty && now - inc.lastAckSentMs >= 30) {
        _sendTransferAck(
          inc.id,
          inc.baseSeq,
          _buildSackMask(inc),
          complete: false,
        );
        inc.ackDirty = false;
        inc.chunksSinceAck = 0;
        inc.lastAckSentMs = now;
      }
    }
  }

  void _sendTransferStart(_OutgoingTransfer tr) {
    final nameBytes = utf8.encode(tr.summaryName);
    final buf = Uint8List(24 + nameBytes.length);
    final bd = ByteData.sublistView(buf);
    bd.setUint8(0, _kindTransferStart);
    bd.setUint32(1, tr.id, Endian.little);
    bd.setUint8(5, tr.type.wireValue);
    bd.setInt64(6, tr.payload.length, Endian.little);
    bd.setUint32(14, tr.totalChunks, Endian.little);
    bd.setInt32(18, tr.itemCount, Endian.little);
    bd.setUint16(22, nameBytes.length, Endian.little);
    buf.setAll(24, nameBytes);
    _sendRaw(buf);
  }

  void _sendStartAck(int id, bool accepted, int reason) {
    final bd = ByteData(7)
      ..setUint8(0, _kindTransferStartAck)
      ..setUint32(1, id, Endian.little)
      ..setUint8(5, accepted ? 1 : 0)
      ..setUint8(6, reason);
    _sendRaw(bd.buffer.asUint8List());
  }

  void _sendTransferChunk(_OutgoingTransfer tr, int seq) {
    final start = seq * _chunkSize;
    final end = (start + _chunkSize).clamp(0, tr.payload.length);
    final slice = Uint8List.sublistView(tr.payload, start, end);
    final crc = _crc32(slice);
    final buf = Uint8List(13 + slice.length);
    final bd = ByteData.sublistView(buf);
    bd.setUint8(0, _kindTransferChunk);
    bd.setUint32(1, tr.id, Endian.little);
    bd.setUint32(5, seq, Endian.little);
    bd.setUint32(9, crc, Endian.little);
    buf.setAll(13, slice);
    _sendRaw(buf);
  }

  int _buildSackMask(_IncomingTransfer inc) {
    var mask = 0;
    for (final seq in inc.outOfOrder.keys) {
      final bit = seq - inc.baseSeq;
      if (bit >= 0 && bit < 53) {
        mask |= (1 << bit);
      }
    }
    return mask;
  }

  void _sendTransferAck(
    int id,
    int baseSeq,
    int sackMask, {
    required bool complete,
  }) {
    final bd = ByteData(18)
      ..setUint8(0, _kindTransferAck)
      ..setUint32(1, id, Endian.little)
      ..setUint32(5, baseSeq, Endian.little)
      ..setUint32(9, sackMask & 0xFFFFFFFF, Endian.little)
      ..setUint32(13, (sackMask >> 32) & 0xFFFFFFFF, Endian.little)
      ..setUint8(17, complete ? 1 : 0);
    _sendRaw(bd.buffer.asUint8List());
  }

  static List<int> _buildCrc32Table() {
    final table = List<int>.filled(256, 0);
    for (var i = 0; i < 256; i++) {
      var c = i;
      for (var j = 0; j < 8; j++) {
        c = (c & 1) != 0 ? (0xEDB88320 ^ (c >>> 1)) : (c >>> 1);
      }
      table[i] = c & 0xFFFFFFFF;
    }
    return table;
  }

  static int _crc32(Uint8List data) {
    var crc = 0xFFFFFFFF;
    for (var i = 0; i < data.length; i++) {
      crc = _crc32Table[(crc ^ data[i]) & 0xFF] ^ (crc >>> 8);
    }
    return (crc ^ 0xFFFFFFFF) & 0xFFFFFFFF;
  }

  void dispose() {
    _disposed = true;
    _pumpTimer?.cancel();
    _outgoing.clear();
    _incoming.clear();
    _clipboardTextCtrl.close();
    _clipboardImageCtrl.close();
    _filesReceivedCtrl.close();
    _desktopWallpaperCtrl.close();
    _progressCtrl.close();
  }
}
