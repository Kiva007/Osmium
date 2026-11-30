import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:osmium_mac/app.dart';
import 'package:osmium_mac/core/input/hid_key_map.dart';
import 'package:osmium_mac/core/models/osmium_settings.dart';
import 'package:osmium_mac/services/account/account_service.dart';
import 'package:osmium_mac/services/engine/osmium_engine.dart';
import 'package:osmium_mac/services/engine/platform_bridge.dart';
import 'package:osmium_mac/services/session/remote_session_controller.dart';
import 'package:osmium_mac/services/signaling/signaling_client.dart';
import 'package:osmium_mac/services/storage/secure_storage_service.dart';
import 'package:osmium_mac/services/storage/settings_repository.dart';
import 'package:osmium_mac/state/app_controller.dart';

class _OfflineApp extends AppController {
  _OfflineApp({required super.accountService, required super.signaling})
    : super(settingsRepo: SettingsRepository());

  @override
  Future<void> initialize() async {}
}

class _EngineWithoutAv1 extends OsmiumEngine {
  @override
  bool get isAvailable => true;

  @override
  bool get supportsAv1 => false;
}

void main() {
  test('a saved AV1 preference fails before contacting the host', () async {
    final signaling = SignalingClient();
    final session = RemoteSessionController(
      engine: _EngineWithoutAv1(),
      platformBridge: PlatformBridge(),
      signaling: signaling,
      initialSettings: const OsmiumSettings(codecPref: VideoCodecPref.av1),
    );
    addTearDown(signaling.dispose);
    addTearDown(session.dispose);
    await session.connect(
      const SessionConnectRequest(
        targetDeviceId: '123456789',
        targetDeviceName: 'Windows',
      ),
      ltoken: '',
    );
    expect(session.phase, SessionPhase.failed);
    expect(session.errorMessage, contains('此 Mac 不支持 AV1'));
  });
  test('physical Mac keys map to Windows scan codes and modifiers', () {
    expect(HidKeyMap.lookup(0x00070004)?.scan, 0x1E);
    expect(HidKeyMap.lookup(0x4F)?.isExtended, isTrue);
    expect(HidKeyMap.lookup(HidKeyMap.leftGui)?.vk, 0xA2);
    expect(
      HidKeyMap.lookup(HidKeyMap.leftGui, command: CommandKeyMapping.win)?.vk,
      0x5B,
    );
  });

  test('desktop settings survive persistence', () {
    const original = OsmiumSettings(
      sessionWindowMode: SessionWindowMode.fullScreen,
      commandKeyMapping: CommandKeyMapping.win,
      swapMouseButtons: true,
      relayOnly: true,
      hiddenSidebarDeviceIds: ['123456789'],
      requireApprovalDialog: true,
      useFixedAccessCode: true,
    );
    final restored = OsmiumSettings.fromJson(original.toJson());
    expect(restored.toJson(), original.toJson());
  });

  testWidgets('desktop sidebar opens the connect and settings pages', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(760, 520));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final service = AccountService(SecureStorageService());
    final signaling = SignalingClient();
    final app = _OfflineApp(accountService: service, signaling: signaling);
    addTearDown(service.dispose);
    addTearDown(signaling.dispose);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [appControllerProvider.overrideWith((_) => app)],
        child: const OsmiumMacApp(),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('开始远程协助'), findsOneWidget);
    await tester.tap(find.text('开始协助').first);
    await tester.pumpAndSettle();
    expect(find.text('最近连接'), findsOneWidget);
    expect(find.text('允许远程控制'), findsOneWidget);
    expect(
      tester.getTopLeft(find.text('设备码')).dy,
      lessThan(tester.getTopLeft(find.text('伙伴设备')).dy),
    );
    expect(
      tester.getTopLeft(find.text('伙伴设备')).dy,
      lessThan(tester.getTopLeft(find.text('最近连接')).dy),
    );
    await tester.tap(find.text('设置'));
    await tester.pumpAndSettle();
    expect(find.text('串流时防止睡眠'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
