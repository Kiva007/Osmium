import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:osmium_mac/core/models/osmium_settings.dart';
import 'package:osmium_mac/core/models/gamepad_mapping.dart';
import 'package:osmium_mac/services/engine/platform_bridge.dart';
import 'package:osmium_mac/services/session/aux_channel.dart';
import 'package:osmium_mac/services/session/clipboard_image.dart';
import 'package:osmium_mac/services/session/session_clipboard.dart';
import 'package:osmium_mac/services/signaling/local_proxy_policy.dart';

void main() {
  test(
    'Windows feature direction is bidirectional and host transfer IDs are even',
    () {
      final pending = <Uint8List>[];
      final controller = AuxTransferChannel(
        sendRaw: (bytes) {
          pending.add(bytes);
          return true;
        },
      );
      addTearDown(controller.dispose);
      final sent = <Uint8List>[];
      final host = AuxTransferChannel(
        isHost: true,
        sendRaw: (bytes) {
          sent.add(bytes);
          return true;
        },
      );
      addTearDown(host.dispose);
      host.sendFeatureConfig(sharedClipboard: true, fileTransfer: true);
      expect(host.canSendClipboard, isFalse);
      controller.sendFeatureConfig(sharedClipboard: true, fileTransfer: true);
      final config = pending.single;
      expect(config[7], 0);
      host.handleIncomingPacket(config);
      expect(sent.single[5], 1);
      expect(controller.canAutomaticallySendFile, isFalse);
      controller.handleIncomingPacket(sent.single);
      expect(controller.canAutomaticallySendFile, isTrue);
      expect(host.canSendFile, isTrue);
      host.sendClipboardText('你好');
      expect(ByteData.sublistView(sent.last).getUint32(1, Endian.little), 2);
      controller.sendFeatureConfig(
        sharedClipboard: true,
        fileTransfer: true,
        direction: FileTransferDirection.controllerToHost,
      );
      final nextConfig = pending.last;
      expect(nextConfig[7], 1);
      host.handleIncomingPacket(nextConfig);
      host.handleIncomingPacket(config);
      expect(host.canSendFile, isFalse);
      host.sendFeatureConfig(sharedClipboard: true, fileTransfer: false);
      host.handleIncomingPacket(nextConfig);
      controller.handleIncomingPacket(sent.last);
      expect(controller.canSendFile, isFalse);

      host.sendFeatureConfig(sharedClipboard: true, fileTransfer: true);
      controller.sendFeatureConfig(
        sharedClipboard: true,
        fileTransfer: true,
        direction: FileTransferDirection.hostToController,
      );
      expect(pending.last[7], 2);
      host.handleIncomingPacket(pending.last);
      controller.handleIncomingPacket(sent.last);
      expect(host.canSendFile, isTrue);
      expect(controller.canSendFile, isFalse);
    },
  );

  testWidgets('clipboard watches only a focused, permitted session', (
    tester,
  ) async {
    final packets = <Uint8List>[];
    final channel = AuxTransferChannel(
      sendRaw: (bytes) {
        packets.add(bytes);
        return true;
      },
    );
    channel.sendFeatureConfig(sharedClipboard: true, fileTransfer: false);
    final platform = _TestClipboard();
    var focused = true;
    var sharing = true;
    final clipboard = SessionClipboard(
      platform: platform,
      channel: channel,
      canShare: () => sharing,
      canWatch: () => focused,
    );
    Iterable<Uint8List> starts() => packets.where((packet) => packet[0] == 10);
    const interval = Duration(milliseconds: 250);
    try {
      await tester.pump(interval);
      expect(starts(), isEmpty);
      focused = false;
      platform.revision++;
      await tester.pump(interval);
      expect(starts(), isEmpty);
      focused = true;
      await tester.pump(interval);
      expect(starts(), hasLength(1));
      await tester.pump(interval);
      expect(starts(), hasLength(1));
      sharing = false;
      platform.revision++;
      await tester.pump(interval);
      expect(starts(), hasLength(1));
      sharing = true;
      await tester.pump(interval);
      expect(starts(), hasLength(1));
    } finally {
      clipboard.dispose();
      channel.dispose();
    }
  });

  test('file transfer emits the Windows roots/items manifest', () async {
    final dir = await Directory.systemTemp.createTemp('osmium-parity-');
    addTearDown(() => dir.delete(recursive: true));
    final folder = await Directory('${dir.path}/folder').create();
    await File('${folder.path}/sample.txt').writeAsString('hello');
    final empty = await File('${dir.path}/empty.txt').create();
    final packets = <Uint8List>[];
    final controller = AuxTransferChannel(
      sendRaw: (bytes) {
        packets.add(bytes);
        return true;
      },
    );
    addTearDown(controller.dispose);
    controller.sendFeatureConfig(sharedClipboard: false, fileTransfer: true);
    await controller.sendFiles([folder.path, empty.path]);
    final start = packets.last;
    final id = ByteData.sublistView(start).getUint32(1, Endian.little);
    final ack = ByteData(7)
      ..setUint8(0, 11)
      ..setUint32(1, id, Endian.little)
      ..setUint8(5, 1);
    controller.handleIncomingPacket(ack.buffer.asUint8List());
    await Future<void>.delayed(const Duration(milliseconds: 60));
    final chunk = packets.firstWhere((packet) => packet[0] == 12);
    final payload = Uint8List.sublistView(chunk, 13);
    final manifestLength = ByteData.sublistView(payload)
        .getUint32(0, Endian.little);
    expect(jsonDecode(utf8.decode(payload.sublist(4, 4 + manifestLength))), {
      'roots': ['folder', 'empty.txt'],
      'items': [
        {'rel': 'folder', 'size': 0, 'dir': true},
        {'rel': 'folder/sample.txt', 'size': 5, 'dir': false},
        {'rel': 'empty.txt', 'size': 0, 'dir': false},
      ],
    });
    expect(utf8.decode(payload.sublist(4 + manifestLength)), 'hello');
  });

  test('clipboard images round-trip as Windows raw-deflate DIB', () {
    final bmp = Uint8List(58)
      ..[0] = 0x42
      ..[1] = 0x4d;
    final header = ByteData.sublistView(bmp);
    header.setUint32(2, 58, Endian.little);
    header.setUint32(10, 54, Endian.little);
    header.setUint32(14, 40, Endian.little);
    header.setUint32(18, 1, Endian.little);
    header.setUint32(22, 1, Endian.little);
    header.setUint16(26, 1, Endian.little);
    header.setUint16(28, 24, Endian.little);
    bmp[54] = 0xff;
    final wire = encodeClipboardBmp(bmp)!;
    expect(ZLibCodec(raw: true).decode(wire), bmp.sublist(14));
    expect(decodeClipboardBmp(wire), bmp);
    expect(decodeClipboardBmp(Uint8List.fromList([1, 2, 3])), isNull);
  });

  test('custom mapping persists and translates buttons and axes', () {
    final settings = OsmiumSettings.fromJson({
      'gamepadBindings': {
        'A': 'B',
        'B': '',
        'LX': '-RY',
        'LT': 'X',
        'RY': 'bad',
      },
      'gamepadProfiles': {
        'model:first': {'A': 'X'},
        'model:second': <String, String>{},
      },
    });
    final restored = OsmiumSettings.fromJson(settings.toJson());
    expect(restored.bindingsForGamepad('model:first'), {'A': 'X'});
    expect(restored.bindingsForGamepad('model:second'), isEmpty);
    expect(
      restored.bindingsForGamepad('other-model'),
      settings.gamepadBindings,
    );
    expect(
      GamepadMapping(settings.gamepadBindings)
          .apply(mask: 0x6000, lx: 123, ly: -1, rx: 2, ry: 1000, lt: 0, rt: 25),
      (0x5000, -1000, -1, 2, 1000, 255, 25),
    );
  });

  test('proxy setting applies to WSS without changing the endpoint', () {
    final proxy = LocalProxyPolicy()
      ..systemProxy = {'https://example.test:443': 'PROXY localhost:8080'};
    final url = Uri.parse('wss://example.test/relay');
    expect(proxy.findProxy(url), 'DIRECT');
    proxy.bypass = false;
    expect(proxy.findProxy(url), 'PROXY localhost:8080');
  });
}

class _TestClipboard extends PlatformBridge {
  int revision = 1;

  @override
  Future<Map<Object?, Object?>> readSessionClipboard({
    int? previousRevision,
    bool manual = false,
    bool includeTextAndImage = true,
    bool includeFiles = false,
  }) async => {
    'revision': revision,
    if (manual || (previousRevision != null && previousRevision != revision))
      'text': 'Example',
  };
}
