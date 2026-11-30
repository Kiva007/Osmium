import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:osmium_mac/services/session/aux_channel.dart';

Uint8List _transferStart(AuxTransferType type, int bytes, int chunks) =>
    (ByteData(24)
          ..setUint8(0, 10)
          ..setUint32(1, 2, Endian.little)
          ..setUint8(5, type.wireValue)
          ..setInt64(6, bytes, Endian.little)
          ..setUint32(14, chunks, Endian.little)
          ..setInt32(18, 1, Endian.little))
        .buffer
        .asUint8List();

void main() {
  test('a malformed file batch is canceled without a completion ACK', () async {
    final sent = <Uint8List>[];
    final channel = AuxTransferChannel(
      sendRaw: (packet) {
        sent.add(packet);
        return true;
      },
    );
    addTearDown(channel.dispose);
    channel.sendFeatureConfig(sharedClipboard: false, fileTransfer: true);
    channel.handleIncomingPacket(
      _transferStart(AuxTransferType.fileBatch, 4, 1),
    );
    final chunk = ByteData(17)
      ..setUint8(0, 12)
      ..setUint32(1, 2, Endian.little)
      ..setUint32(9, 0x2144df1c, Endian.little); // CRC32 of four zero bytes.
    channel.handleIncomingPacket(chunk.buffer.asUint8List());
    await Future<void>.delayed(Duration.zero);
    expect(sent.map((packet) => packet.first), [1, 11, 14]);
    expect(sent.last[5], 4);
  });

  test('Aux receiver honors file preference and transfer dimensions', () {
    final sent = <Uint8List>[];
    final channel = AuxTransferChannel(
      sendRaw: (bytes) {
        sent.add(bytes);
        return true;
      },
    );
    addTearDown(channel.dispose);

    channel.sendFeatureConfig(sharedClipboard: true, fileTransfer: false);
    channel.handleIncomingPacket(
      _transferStart(AuxTransferType.fileBatch, 50, 1),
    );
    expect(sent.last[5], 0);

    channel.sendFeatureConfig(sharedClipboard: true, fileTransfer: true);
    channel.handleIncomingPacket(
      _transferStart(AuxTransferType.fileBatch, 50, 10),
    );
    expect(sent.last[5], 0);
    channel.handleIncomingPacket(
      _transferStart(AuxTransferType.fileBatch, 50, 1),
    );
    expect(sent.last[5], 1);
  });
}
