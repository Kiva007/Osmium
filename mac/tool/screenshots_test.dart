// Renders the main pages with demo data: flutter test tool/screenshots_test.dart
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:osmium_mac/app.dart';
import 'package:osmium_mac/core/models/account_models.dart';
import 'package:osmium_mac/core/models/device_identity.dart';
import 'package:osmium_mac/core/models/osmium_settings.dart';
import 'package:osmium_mac/services/account/account_service.dart';
import 'package:osmium_mac/services/engine/platform_bridge.dart';
import 'package:osmium_mac/services/session/host_session_controller.dart';
import 'package:osmium_mac/services/signaling/signaling_client.dart';
import 'package:osmium_mac/services/storage/secure_storage_service.dart';
import 'package:osmium_mac/services/storage/settings_repository.dart';
import 'package:osmium_mac/state/app_controller.dart';

final _bridge = _DemoBridge();
final _now = DateTime(2026, 11, 30, 10).millisecondsSinceEpoch;

class _DemoBridge extends PlatformBridge {
  @override
  Future<List<GamepadInfo>> listGamepads() async => const [
    GamepadInfo(
      index: 0,
      name: 'DualSense Wireless Controller',
      vendor: 'Sony',
    ),
  ];

  @override
  Future<Map<Object?, Object?>?> desktopOptions() async => {
    'menuBar': true,
    'login': false,
  };

  @override
  Stream<NativeInputEvent> get events => const Stream.empty();

  @override
  Future<String?> desktopWallpaperPath() async =>
      r'C:\Windows\Web\4K\Wallpaper\Windows\img0_1920x1200.jpg';
}

class _DemoHost extends HostSessionController {
  _DemoHost(AppController app)
    : super(app.signaling, app.engine, app.platformBridge, () => app.settings);

  @override
  bool get enabled => true;

  @override
  String get code => 'K7M4Q2';
}

class _DemoApp extends AppController {
  _DemoApp({
    required super.accountService,
    required super.signaling,
    required this.loggedIn,
    this.dark = false,
  }) : super(settingsRepo: SettingsRepository(), platformBridge: _bridge);

  final bool loggedIn;
  final bool dark;

  @override
  Future<void> initialize() async {}

  @override
  bool get initialized => true;

  late final HostSessionController _host = _DemoHost(this);

  @override
  HostSessionController get host => _host;

  @override
  DeviceIdentity get identity =>
      const DeviceIdentity(deviceId: '512408736', deviceName: 'MacBook Pro');

  @override
  OsmiumSettings get settings => OsmiumSettings(
    themePreference: dark ? ThemePreference.dark : ThemePreference.system,
  );

  @override
  bool get isLoggedIn => loggedIn;

  @override
  String? wallpaperPathFor(String deviceId) => deviceId == '731905264'
      ? r'C:\Windows\Web\4K\Wallpaper\Windows\img19_1920x1200.jpg'
      : null;

  @override
  bool get refreshingDevices => false;

  @override
  AccountSessionData? get account => loggedIn
      ? const AccountSessionData(
          userId: 'demo',
          email: 'demo@example.com',
          username: 'Demo',
          stoken: '',
          stokenExpiresAtUnix: 0,
          ltoken: '',
          ltokenExpiresAtUnix: 0,
        )
      : null;

  @override
  List<AccountDeviceDto> get accountDevices => loggedIn
      ? const [
          AccountDeviceDto(
            deviceId: '731905264',
            deviceName: 'Studio PC',
            osVersion: 'Windows 11',
            isOnline: true,
            allowQuickLaunch: true,
            allowRemotePower: true,
          ),
          AccountDeviceDto(
            deviceId: '208617495',
            deviceName: 'Office Laptop',
            osVersion: 'Windows 11',
            allowRemotePower: true,
            wolMacs: ['00:11:22:33:44:55'],
          ),
          AccountDeviceDto(
            deviceId: '864213579',
            deviceName: 'Living Room',
            osVersion: 'Windows 11',
            lastIp: '192.168.1.24',
            isOnline: true,
            isBeingControlled: true,
            controllerUserName: 'Alex',
            controllerDeviceId: '377105928',
            controllerUserId: 'other',
          ),
        ]
      : const [];

  @override
  AccountDeviceDto? findAccountDevice(String deviceId) =>
      accountDevices.where((d) => d.deviceId == deviceId).firstOrNull;

  @override
  List<QuickLaunchAppDto> get quickLaunchApps => loggedIn
      ? const [
          QuickLaunchAppDto(
            id: '1',
            deviceId: '731905264',
            deviceName: 'Studio PC',
            name: 'Steam',
            exePath: r'C:\Program Files (x86)\Steam\steam.exe',
            deviceOnline: true,
            allowRemote: true,
            allowQuickLaunch: true,
          ),
          QuickLaunchAppDto(
            id: '2',
            deviceId: '731905264',
            deviceName: 'Studio PC',
            name: 'Visual Studio Code',
            exePath: r'C:\Program Files\Microsoft VS Code\Code.exe',
            deviceOnline: true,
            allowRemote: true,
            allowQuickLaunch: true,
          ),
        ]
      : const [];

  @override
  List<ConnectionHistoryEntry> get history => [
    ConnectionHistoryEntry(
      deviceId: '731905264',
      deviceName: 'Studio PC',
      lastConnectedAtMs: _now,
      sameAccount: true,
    ),
    ConnectionHistoryEntry(
      deviceId: '864213579',
      deviceName: 'Living Room',
      lastConnectedAtMs: _now - 86400000,
    ),
  ];
}

Future<void> _loadFonts() async {
  final cjk = File(r'C:\Windows\Fonts\msyh.ttc').readAsBytesSync();
  for (final family in [
    '.AppleSystemUIFont',
    'Roboto',
    'CupertinoSystemText',
    'CupertinoSystemDisplay',
  ]) {
    await (FontLoader(
      family,
    )..addFont(Future.value(ByteData.sublistView(cjk)))).load();
  }
  final manifest =
      jsonDecode(await rootBundle.loadString('FontManifest.json')) as List;
  for (final entry in manifest.cast<Map<String, dynamic>>()) {
    final loader = FontLoader(entry['family'] as String);
    for (final font in (entry['fonts'] as List).cast<Map<String, dynamic>>()) {
      loader.addFont(rootBundle.load(font['asset'] as String));
    }
    await loader.load();
  }
}

void main() {
  const out = 'build/screenshots';
  setUpAll(() async {
    await _loadFonts();
    Directory(out).createSync(recursive: true);
  });

  final pages = <(String, String?, bool)>[
    ('1_local', null, true),
    ('2_peer', 'Studio PC', true),
    ('2b_peer_offline', 'Office Laptop', true),
    ('2c_peer_controlled', '● Living Room', true),
    ('3_connect', '开始协助', true),
    ('4_quick_launch', '快速启动', true),
    ('5_gamepad', '手柄映射', true),
    ('6_account', 'Demo', true),
    ('7_settings', '设置', true),
    ('8_connect_dark', '开始协助', true),
  ];
  for (final (name, tab, loggedIn) in pages) {
    testWidgets(name, (tester) async {
      tester.view.physicalSize = const Size(1920, 1240);
      tester.view.devicePixelRatio = 2;
      addTearDown(tester.view.reset);
      final service = AccountService(SecureStorageService());
      final signaling = SignalingClient();
      final app = _DemoApp(
        accountService: service,
        signaling: signaling,
        loggedIn: loggedIn,
        dark: name.endsWith('dark'),
      );
      addTearDown(service.dispose);
      addTearDown(signaling.dispose);
      final key = GlobalKey();
      await tester.pumpWidget(
        RepaintBoundary(
          key: key,
          child: ProviderScope(
            overrides: [
              appControllerProvider.overrideWith((_) => app),
              platformBridgeProvider.overrideWithValue(_bridge),
            ],
            child: const OsmiumMacApp(),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 500));
      if (tab != null) {
        await tester.tap(find.text(tab).first);
        await tester.pump(const Duration(milliseconds: 800));
      }
      await tester.pump(const Duration(milliseconds: 800));
      await tester.runAsync(() async {
        final boundary =
            key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
        final image = await boundary.toImage(pixelRatio: 2);
        final png = await image.toByteData(format: ui.ImageByteFormat.png);
        File('$out/$name.png').writeAsBytesSync(png!.buffer.asUint8List());
      });
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 10));
    });
  }
}
