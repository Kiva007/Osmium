import 'dart:ffi' show Pointer, Void;

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:osmium_mac/app.dart';
import 'package:osmium_mac/core/input/hid_key_map.dart';
import 'package:osmium_mac/core/models/host_status.dart';
import 'package:osmium_mac/core/models/osmium_settings.dart';
import 'package:osmium_mac/services/account/account_service.dart';
import 'package:osmium_mac/services/engine/osmium_engine.dart';
import 'package:osmium_mac/services/engine/platform_bridge.dart';
import 'package:osmium_mac/services/session/host_capture_config.dart';
import 'package:osmium_mac/services/session/remote_session_controller.dart';
import 'package:osmium_mac/services/signaling/signaling_client.dart';
import 'package:osmium_mac/services/storage/secure_storage_service.dart';
import 'package:osmium_mac/services/storage/settings_repository.dart';
import 'package:osmium_mac/state/app_controller.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _WallpaperPicker extends PlatformBridge {
  @override
  Future<bool?> choosePrivacyWallpaper() async => true;
}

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

class _RecordingAudioEngine extends OsmiumEngine {
  final speakerRequests = <bool>[];

  @override
  void setVirtualAudio(
    Pointer<Void>? session, {
    required bool virtualSpeaker,
    required bool virtualMic,
  }) => speakerRequests.add(virtualSpeaker);
}

class _TestSession extends RemoteSessionController {
  _TestSession(SignalingClient signaling, {OsmiumEngine? engine})
    : super(
        engine: engine ?? OsmiumEngine(),
        platformBridge: PlatformBridge(),
        signaling: signaling,
        initialSettings: const OsmiumSettings(),
      );

  @override
  HostSessionStatusDto hostStatus = const HostSessionStatusDto();
  final actions = <int>[];

  @override
  void sendSystemAction(int action) => actions.add(action);
}

void main() {
  test('privacy wallpaper only applies to an opted-in input session', () {
    const wallpaper = '/local/privacy-wallpaper.jpg';
    const settings = OsmiumSettings(
      hostAllowPrivacyScreen: true,
      hostUsePrivacyWallpaper: true,
    );
    HostCaptureConfig capture(OsmiumSettings s, {bool viewOnly = false}) =>
        HostCaptureConfig.fromSettings(
          s,
          viewOnly: viewOnly,
          privacyWallpaperPath: wallpaper,
        );

    expect(capture(settings).privacyWallpaperPath, wallpaper);
    final viewOnly = capture(settings, viewOnly: true);
    expect(viewOnly.allowPrivacyScreen, isFalse);
    expect(viewOnly.privacyWallpaperPath, isNull);
    expect(
      capture(settings.copyWith(hostAllowInputControl: false))
          .allowPrivacyScreen,
      isFalse,
    );
    expect(
      capture(settings.copyWith(hostAllowPrivacyScreen: false))
          .privacyWallpaperPath,
      isNull,
    );
    final black = capture(settings.copyWith(hostUsePrivacyWallpaper: false));
    expect(black.allowPrivacyScreen, isTrue);
    expect(black.privacyWallpaperPath, isNull);
  });

  test('privacy controls follow the reported host capability and state', () {
    final signaling = SignalingClient();
    final session = _TestSession(signaling);
    addTearDown(signaling.dispose);
    addTearDown(session.dispose);

    session.togglePrivacyScreen();
    expect(session.actions, isEmpty);
    session.hostStatus = HostSessionStatusDto.fromJson({
      'allowPrivacyScreen': true,
      'screenLocked': true,
    });
    session.togglePrivacyScreen();
    expect(session.actions, isEmpty);
    session.hostStatus = HostSessionStatusDto.fromJson({
      'allowPrivacyScreen': true,
    });
    session.togglePrivacyScreen();
    session.hostStatus = HostSessionStatusDto.fromJson({
      'allowPrivacyScreen': true,
      'privacyScreenActive': true,
      'screenLocked': true,
    });
    session.togglePrivacyScreen();
    expect(session.actions, [6, 7]);
  });

  test('speaker mute uses the shared audio action only on supported hosts', () {
    final signaling = SignalingClient();
    final engine = _RecordingAudioEngine();
    final session = _TestSession(signaling, engine: engine);
    addTearDown(signaling.dispose);
    addTearDown(session.dispose);

    session.hostStatus = HostSessionStatusDto.fromJson({'platform': 'macos'});
    session.toggleVirtualSpeaker();
    expect(engine.speakerRequests, isEmpty);
    session.hostStatus = HostSessionStatusDto.fromJson({
      'platform': 'macos',
      'speakerMuteSupported': true,
    });
    session.toggleVirtualSpeaker();
    session.toggleVirtualSpeaker();
    expect(engine.speakerRequests, [true, false]);

    // The Windows host predates the Mac-specific capability field.
    session.hostStatus = const HostSessionStatusDto();
    session.toggleVirtualSpeaker();
    expect(engine.speakerRequests, [true, false, true]);
  });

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
      gamepadMouse: true,
      udpVideoMtu: 1100,
      relayOnly: true,
      hiddenSidebarDeviceIds: ['123456789'],
      requireApprovalDialog: true,
      useFixedAccessCode: true,
      hostAllowPrivacyScreen: true,
      hostUsePrivacyWallpaper: true,
      muteHostSpeakers: true,
    );
    final restored = OsmiumSettings.fromJson(original.toJson());
    expect(restored.toJson(), original.toJson());
  });

  testWidgets('desktop sidebar opens the connect and settings pages', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    await tester.binding.setSurfaceSize(const Size(760, 520));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final service = AccountService(SecureStorageService());
    final signaling = SignalingClient();
    final app = _OfflineApp(accountService: service, signaling: signaling);
    addTearDown(service.dispose);
    addTearDown(signaling.dispose);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          appControllerProvider.overrideWith((_) => app),
          platformBridgeProvider.overrideWithValue(_WallpaperPicker()),
        ],
        child: const OsmiumMacApp(disableWallpaperTinting: true),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('开始远程协助'), findsOneWidget);
    await tester.tap(find.text('开始协助').first);
    await tester.pumpAndSettle();
    expect(find.text('最近连接'), findsOneWidget);
    expect(find.text('允许他人远程协助'), findsOneWidget);
    expect(
      tester.getTopLeft(find.text('本设备ID')).dy,
      lessThan(tester.getTopLeft(find.text('远控伙伴设备')).dy),
    );
    expect(
      tester.getTopLeft(find.text('远控伙伴设备')).dy,
      lessThan(tester.getTopLeft(find.text('最近连接')).dy),
    );
    await tester.tap(find.text('设置'));
    await tester.pumpAndSettle();
    expect(find.text('串流时防止睡眠'), findsOneWidget);
    await tester.tap(find.text('采集与安全'));
    await tester.pumpAndSettle();
    expect(find.text('允许隐私屏'), findsOneWidget);
    expect(find.text('隐私屏壁纸'), findsOneWidget);
    final choose = find.text('选择图片');
    await tester.ensureVisible(choose);
    await tester.tap(choose);
    await tester.pumpAndSettle();
    expect(app.settings.hostUsePrivacyWallpaper, isTrue);
    expect(find.text('更换图片'), findsOneWidget);
    await tester.tap(find.text('恢复黑屏'));
    await tester.pumpAndSettle();
    expect(app.settings.hostUsePrivacyWallpaper, isFalse);
    expect(tester.takeException(), isNull);
  });
}
