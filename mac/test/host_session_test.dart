import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:osmium_mac/core/models/osmium_settings.dart';
import 'package:osmium_mac/services/engine/osmium_engine.dart';
import 'package:osmium_mac/services/engine/platform_bridge.dart';
import 'package:osmium_mac/services/network/wake_on_lan_service.dart';
import 'package:osmium_mac/services/session/host_account_actions.dart';
import 'package:osmium_mac/services/session/host_session_controller.dart';
import 'package:osmium_mac/services/signaling/signaling_client.dart';
import 'package:osmium_mac/services/storage/settings_repository.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Signaling extends SignalingClient {
  final incoming = StreamController<IncomingConnectEvent>.broadcast();
  final proofs = StreamController<(String, String, String)>.broadcast();
  final sent = StreamController<Map<String, dynamic>>.broadcast();
  bool acceptsConnections = false;
  bool authenticated = false;

  @override
  bool get isAccountAuthenticated => authenticated;

  @override
  Stream<IncomingConnectEvent> get incomingConnectStream => incoming.stream;
  @override
  Stream<(String, String, String)> get hostAuthStream => proofs.stream;
  @override
  void setAllowRemote(bool enabled) => acceptsConnections = enabled;
  @override
  bool sendJson(Map<String, dynamic> payload) {
    sent.add(payload);
    return true;
  }

  @override
  void dispose() {
    unawaited(sent.close());
    unawaited(incoming.close());
    unawaited(proofs.close());
    super.dispose();
  }
}

class _Engine extends OsmiumEngine {
  String? code;

  @override
  bool get isAvailable => true;
  @override
  NativeKeyPair? generateKeyPair() => NativeKeyPair(
    handle: Pointer<Void>.fromAddress(1),
    publicKeySpkiDer: Uint8List.fromList([2]),
  );
  @override
  void destroyKeyPair(Pointer<Void>? handle) {}
  @override
  DerivedSessionMaterial? deriveSessionMaterial({
    required Pointer<Void> keyHandle,
    required Uint8List peerPubSpkiDer,
    required Uint8List sessionToken16,
    required Uint8List challengeNonce,
    required String accessCode,
    bool localIsHost = false,
  }) {
    expect(localIsHost, isTrue);
    expect(challengeNonce.length, 16);
    code ??= accessCode;
    return DerivedSessionMaterial(
      aesKey32: Uint8List(32),
      authTag32: Uint8List(32)..[0] = accessCode == 'FIXED1' ? 2 : 1,
    );
  }
}

class _Permissions extends PlatformBridge {
  String? result = 'ready';
  final powerActions = <String>[];

  @override
  Future<String?> hostPermissions({bool request = false}) async => result;

  @override
  Future<void> performPowerAction(String action) async =>
      powerActions.add(action);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'legacy generic Mac name becomes the system name; manual names are kept',
    () async {
      SharedPreferences.setMockInitialValues({'osmium_device_name': 'Mac'});
      final repo = SettingsRepository();
      expect(
        (await repo.loadOrCreateIdentity(systemName: 'Studio Mac mini'))
            .deviceName,
        'Studio Mac mini',
      );
      await repo.saveDeviceName('Mac');
      expect(
        (await repo.loadOrCreateIdentity(systemName: 'Studio Mac mini'))
            .deviceName,
        'Mac',
      );
    },
  );

  test('wake profile requires enabled macOS womp', () {
    expect(
      WakeOnLanService.wakeForNetworkAccessEnabled(
        'Currently in use:\n womp 1\n sleep 10',
      ),
      isTrue,
    );
    expect(WakeOnLanService.wakeForNetworkAccessEnabled(' womp 0\n'), isFalse);
    expect(WakeOnLanService.wakeForNetworkAccessEnabled(' womp 10\n'), isFalse);
    expect(
      WakeOnLanService.wakeForNetworkAccessEnabled(' powernap 1\n'),
      isFalse,
    );
  });

  testWidgets('remote power checks account, target, freshness and replay', (
    tester,
  ) async {
    final signaling = _Signaling()..authenticated = true;
    final platform = _Permissions();
    var settings = const OsmiumSettings(hostAllowRemotePower: true);
    final host = HostSessionController(
      signaling,
      _Engine(),
      platform,
      () => settings,
    );
    final actions = HostAccountActions(
      signaling,
      platform,
      host,
      () => settings,
      () => 'owner',
      () => '123456789',
    );
    final command = <String, Object>{
      'type': 'power_command',
      'requesterUserId': 'owner',
      'targetDeviceId': '123456789',
      'commandId': 'one',
      'issuedAt': DateTime.now().millisecondsSinceEpoch,
      'action': 'restart',
      'delaySeconds': 1,
    };
    try {
      await actions.handle({...command, 'requesterUserId': 'another-user'});
      await actions.handle({...command, 'targetDeviceId': '987654321'});
      await actions.handle({
        ...command,
        'issuedAt': (command['issuedAt'] as int) - 61000,
      });
      signaling.authenticated = false;
      await actions.handle(command);
      signaling.authenticated = true;
      final disabled = actions.handle(command);
      settings = settings.copyWith(hostAllowRemotePower: false);
      await tester.pump(const Duration(seconds: 1));
      await disabled;
      expect(platform.powerActions, isEmpty);

      settings = settings.copyWith(hostAllowRemotePower: true);
      await actions.handle(command);
      final accepted = actions.handle({...command, 'commandId': 'two'});
      await tester.pump(const Duration(seconds: 1));
      await accepted;
      await actions.handle({...command, 'commandId': 'two'});
      expect(platform.powerActions, ['restart']);
    } finally {
      actions.dispose();
      host.dispose();
      signaling.dispose();
    }
  });

  for (final valid in [false, true]) {
    test(
      'host ${valid ? 'accepts the correct' : 'rejects an incorrect'} temporary code proof',
      () async {
        final signaling = _Signaling();
        final engine = _Engine();
        final permissions = _Permissions()..result = 'input';
        final host = HostSessionController(
          signaling,
          engine,
          permissions,
          () => const OsmiumSettings(),
        );
        addTearDown(signaling.dispose);
        addTearDown(host.dispose);
        expect(host.enabled, isFalse);
        await host.setEnabled(true);
        expect(signaling.acceptsConnections, isFalse);
        expect(host.code, isEmpty);
        permissions.result = 'ready';
        await host.setEnabled(true);
        expect(signaling.acceptsConnections, isTrue);
        expect(host.code, matches(r'^[2-9A-HJ-NP-Z]{6}$'));

        const sid = 'ABABABABABABABABABABABABABABABAB';
        const peer = '123456789';
        final challenge = signaling.sent.stream.firstWhere(
          (m) => m['type'] == 'connect_challenge',
        );
        signaling.incoming.add(
          IncomingConnectEvent({
            'sessionId': sid,
            'clientDeviceId': peer,
            'clientPublicKey': base64Encode([1]),
          }),
        );
        expect((await challenge)['targetClientDeviceId'], peer);
        expect(engine.code, host.code);
        final response = signaling.sent.stream.first;
        final tag = base64Encode(Uint8List(32)..[0] = valid ? 1 : 99);
        signaling.proofs.add((sid, peer, tag));
        final message = await response;
        if (valid) {
          expect(message['type'], 'connect_auth_verified');
        } else {
          expect(message['type'], 'connect_reject');
          expect(message['code'], 'INVALID_ACCESS_CODE');
        }
        await host.setEnabled(false);
        expect(signaling.acceptsConnections, isFalse);
        expect(host.code, isEmpty);
      },
    );
  }

  Future<Map<String, dynamic>> handshake(
    OsmiumSettings settings, {
    String fixed = '',
    int tag = 1,
    bool sameAccount = false,
    Future<bool> Function(IncomingConnectEvent)? confirm,
  }) async {
    final signaling = _Signaling();
    final host =
        HostSessionController(
            signaling,
            _Engine(),
            _Permissions(),
            () => settings,
          )
          ..fixedAccessCode = fixed
          ..confirmIncoming = confirm;
    addTearDown(signaling.dispose);
    addTearDown(host.dispose);
    await host.setEnabled(true);
    const sid = 'CDCDCDCDCDCDCDCDCDCDCDCDCDCDCDCD';
    const peer = '123456789';
    final first = signaling.sent.stream.first;
    signaling.incoming.add(
      IncomingConnectEvent({
        'sessionId': sid,
        'clientDeviceId': peer,
        'clientPublicKey': base64Encode([1]),
        if (sameAccount) ...{
          'sameAccountVerified': true,
          'sameAccountAuthSecret': 'secret',
        },
      }),
    );
    final message = await first;
    if (message['type'] != 'connect_challenge') return message;
    final response = signaling.sent.stream.first;
    signaling.proofs.add((sid, peer, base64Encode(Uint8List(32)..[0] = tag)));
    return response;
  }

  test('fixed code is accepted only while enabled', () async {
    const on = OsmiumSettings(useFixedAccessCode: true);
    expect(
      (await handshake(on, fixed: 'FIXED1', tag: 2))['type'],
      'connect_auth_verified',
    );
    expect(
      (await handshake(on, fixed: 'FIXED1', tag: 1))['type'],
      'connect_auth_verified',
    );
    expect(
      (await handshake(
        const OsmiumSettings(),
        fixed: 'FIXED1',
        tag: 2,
      ))['code'],
      'INVALID_ACCESS_CODE',
    );
  });

  test('approval dialog gates code peers but not the same account', () async {
    const ask = OsmiumSettings(requireApprovalDialog: true);
    var asked = 0;
    Future<bool> deny(IncomingConnectEvent _) async {
      asked++;
      return false;
    }

    final declined = await handshake(ask, confirm: deny);
    expect(declined['type'], 'connect_reject');
    expect(declined['code'], 'USER_DECLINED');
    expect(
      (await handshake(ask, confirm: (_) async => true))['type'],
      'connect_auth_verified',
    );
    expect(
      (await handshake(ask, confirm: deny, sameAccount: true))['type'],
      'connect_auth_verified',
    );
    expect(
      (await handshake(const OsmiumSettings(), confirm: deny))['type'],
      'connect_auth_verified',
    );
    expect(asked, 1);
  });
}
