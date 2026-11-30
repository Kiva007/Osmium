import 'package:flutter/cupertino.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:macos_ui/macos_ui.dart';

import '../../core/constants/osmium_constants.dart';
import '../../core/models/device_identity.dart';
import '../../core/models/osmium_settings.dart';
import '../../state/app_controller.dart';
import '../shell/shell_scope.dart';
import '../widgets/osmium_card.dart';
import '../widgets/osmium_dialogs.dart';
import '../widgets/osmium_page.dart';

class SettingsPage extends ConsumerStatefulWidget {
  const SettingsPage({super.key, this.initialTab = 0});

  final int initialTab;

  @override
  ConsumerState<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends ConsumerState<SettingsPage> {
  static const _tabs = [
    '通用',
    '采集与安全',
    '远程开关机',
    '视频',
    '音频与输入',
    '网络',
    '设备',
    '关于',
  ];
  late int _tab = widget.initialTab;
  late final _version = ref.read(platformBridgeProvider).getAppVersion();
  late final _supportsAv1 = ref.read(osmiumEngineProvider).supportsAv1;
  late final _platform = ref.read(platformBridgeProvider);
  late Future<Map<Object?, Object?>?> _desktopOptions = _platform
      .desktopOptions();
  late final AppLifecycleListener _lifecycle;
  bool _changingDesktopOption = false;

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(
      onResume: () =>
          setState(() => _desktopOptions = _platform.desktopOptions()),
    );
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    super.dispose();
  }

  Future<void> _setDesktopOption(bool enabled, {required bool login}) async {
    if (_changingDesktopOption) return;
    setState(() => _changingDesktopOption = true);
    final ok = login
        ? await _platform.setLaunchAtLogin(enabled)
        : await _platform.setMenuBarEnabled(enabled);
    if (!mounted) return;
    setState(() {
      _changingDesktopOption = false;
      _desktopOptions = _platform.desktopOptions();
    });
    if (!ok) OsmiumToast.show(context, '无法更改这项 macOS 设置。');
  }

  /// Returns true when a valid code was saved.
  Future<bool> _editFixedCode(AppController app) async {
    final code = await showOsmiumTextInput(
      context,
      title: '固定安全代码',
      placeholder: '至少4位字符',
      maxLength: 32,
      obscure: true,
    );
    if (code == null) return false;
    if (code.length < 4) {
      if (mounted) OsmiumToast.show(context, '固定安全代码至少需要4位字符');
      return false;
    }
    await app.setFixedAccessCode(code);
    return true;
  }

  @override
  Widget build(BuildContext context) {
    final app = ref.watch(appControllerProvider);
    final s = app.settings;
    final save = app.updateSettings;
    return OsmiumPage(
      title: '设置',
      children: [
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            for (var i = 0; i < _tabs.length; i++)
              Semantics(
                selected: _tab == i,
                child: OsmiumButton(
                  secondary: _tab != i,
                  onPressed: () => setState(() => _tab = i),
                  child: Text(_tabs[i]),
                ),
              ),
          ],
        ),
        switch (_tab) {
          0 => FutureBuilder(
            future: _desktopOptions,
            builder: (context, snapshot) => SettingsGroup(
              children: [
                PopupRow(
                  title: '外观',
                  value: s.themePreference,
                  options: const {
                    ThemePreference.system: '跟随系统',
                    ThemePreference.light: '浅色',
                    ThemePreference.dark: '深色',
                  },
                  onChanged: (v) => save(s.copyWith(themePreference: v)),
                ),
                if (snapshot.data?['menuBar'] case final bool enabled)
                  SwitchRow(
                    title: '关闭窗口后保留在菜单栏',
                    value: enabled,
                    onChanged: _changingDesktopOption
                        ? null
                        : (value) => _setDesktopOption(value, login: false),
                  ),
                if (snapshot.data?['login'] case final bool enabled)
                  SwitchRow(
                    title: '登录时打开 Osmium',
                    value: enabled,
                    onChanged: _changingDesktopOption
                        ? null
                        : (value) => _setDesktopOption(value, login: true),
                  ),
                if (snapshot.data?['loginRequiresApproval'] == true)
                  SettingsRow(
                    title: '请在系统设置中允许 Osmium 登录时打开',
                    onTap: _platform.openLoginItemsSettings,
                  ),
                SwitchRow(
                  title: '串流时防止睡眠',
                  value: s.keepAwake,
                  onChanged: (v) => save(s.copyWith(keepAwake: v)),
                ),
                SwitchRow(
                  title: '共享剪贴板',
                  value: s.sharedClipboardEnabled,
                  onChanged: (v) => save(s.copyWith(sharedClipboardEnabled: v)),
                ),
                SwitchRow(
                  title: '文件传输',
                  value: s.fileTransferEnabled,
                  onChanged: (v) => save(s.copyWith(fileTransferEnabled: v)),
                ),
                if (s.fileTransferEnabled)
                  PopupRow(
                    title: '文件传输方向',
                    value: s.fileTransferDirection,
                    options: const {
                      FileTransferDirection.bidirectional: '双向',
                      FileTransferDirection.controllerToHost: '控制端 → 受控端',
                      FileTransferDirection.hostToController: '受控端 → 控制端',
                    },
                    onChanged: (v) =>
                        save(s.copyWith(fileTransferDirection: v)),
                  ),
              ],
            ),
          ),
          1 => SettingsGroup(
            children: [
              SwitchRow(
                title: '启用固定安全代码',
                value: s.useFixedAccessCode && app.fixedAccessCode.isNotEmpty,
                onChanged: app.host.streaming
                    ? null
                    : (v) async {
                        if (v && app.fixedAccessCode.isEmpty) {
                          if (!await _editFixedCode(app)) return;
                        }
                        await save(
                          app.settings.copyWith(useFixedAccessCode: v),
                        );
                      },
              ),
              SettingsRow(
                title: '固定安全代码',
                enabled: !app.host.streaming,
                trailing: OsmiumButton(
                  secondary: true,
                  onPressed: app.host.streaming
                      ? null
                      : () => _editFixedCode(app),
                  child: Text(app.fixedAccessCode.isEmpty ? '设置' : '修改'),
                ),
              ),
              SwitchRow(
                title: '采集系统声音',
                value: s.hostCaptureAudio,
                onChanged: (v) => save(s.copyWith(hostCaptureAudio: v)),
              ),
              SwitchRow(
                title: '采集鼠标指针',
                value: s.hostCaptureCursor,
                onChanged: (v) => save(s.copyWith(hostCaptureCursor: v)),
              ),
              SwitchRow(
                title: '允许远程键鼠和手柄',
                value: s.hostAllowInputControl,
                onChanged: (v) => save(s.copyWith(hostAllowInputControl: v)),
              ),
              SwitchRow(
                title: '允许同步本机剪贴板',
                caption: '同时允许文件传输时，复制的文件也会发送给控制端。',
                value: s.hostAllowClipboard,
                onChanged: (v) => save(s.copyWith(hostAllowClipboard: v)),
              ),
              SwitchRow(
                title: '允许与本机传输文件',
                value: s.hostAllowFileTransfer,
                onChanged: (v) => save(s.copyWith(hostAllowFileTransfer: v)),
              ),
              SwitchRow(
                title: '允许快速启动本机应用',
                value: s.hostAllowQuickLaunch,
                onChanged: (v) => save(s.copyWith(hostAllowQuickLaunch: v)),
              ),
            ],
          ),
          2 => SettingsGroup(
            children: [
              SwitchRow(
                title: '允许远程电源操作',
                caption: '网络唤醒需要有线网络，并在 macOS 系统设置中开启「唤醒以供网络访问」。',
                value: s.hostAllowRemotePower,
                onChanged: (v) async {
                  if (v &&
                      !await app.platformBridge.requestPowerAuthorization()) {
                    if (context.mounted) {
                      OsmiumToast.show(
                        context,
                        '请在系统设置的自动化权限中允许 Osmium 控制 System Events。',
                      );
                    }
                    return;
                  }
                  await save(app.settings.copyWith(hostAllowRemotePower: v));
                },
              ),
            ],
          ),
          3 => _video(app, s),
          4 => SettingsGroup(
            children: [
              SwitchRow(
                title: '播放主机声音',
                value: s.enableAudio,
                onChanged: (v) => save(s.copyWith(enableAudio: v)),
              ),
              PopupRow(
                title: 'Command 键映射',
                value: s.commandKeyMapping,
                options: const {
                  CommandKeyMapping.ctrl: 'Ctrl',
                  CommandKeyMapping.win: 'Windows',
                },
                onChanged: (v) => save(s.copyWith(commandKeyMapping: v)),
              ),
              SwitchRow(
                title: '将系统快捷键发给远程设备',
                value: s.captureSystemKeys,
                onChanged: (v) async {
                  if (v &&
                      !await app.platformBridge.isAccessibilityTrusted(
                        prompt: true,
                      )) {
                    if (context.mounted) {
                      OsmiumToast.show(context, '请在系统设置中允许 Osmium 使用辅助功能。');
                    }
                    return;
                  }
                  await save(app.settings.copyWith(captureSystemKeys: v));
                },
              ),
              SwitchRow(
                title: '绝对鼠标',
                value: s.absoluteMouse,
                onChanged: (v) => save(s.copyWith(absoluteMouse: v)),
              ),
              SwitchRow(
                title: '交换左右鼠标键',
                value: s.swapMouseButtons,
                onChanged: (v) => save(s.copyWith(swapMouseButtons: v)),
              ),
              SwitchRow(
                title: '反转滚动方向',
                value: s.reverseScroll,
                onChanged: (v) => save(s.copyWith(reverseScroll: v)),
              ),
              SwitchRow(
                title: '多手柄',
                value: s.multiController,
                onChanged: (v) => save(s.copyWith(multiController: v)),
              ),
              SwitchRow(
                title: '交换手柄 AB / XY',
                value: s.swapFaceButtons,
                onChanged: (v) => save(s.copyWith(swapFaceButtons: v)),
              ),
              SwitchRow(
                title: '后台手柄',
                value: s.backgroundGamepad,
                onChanged: (v) => save(s.copyWith(backgroundGamepad: v)),
              ),
            ],
          ),
          5 => SettingsGroup(
            children: [
              SwitchRow(
                title: '绕过本地代理',
                value: s.bypassLocalProxy,
                onChanged: (v) => save(s.copyWith(bypassLocalProxy: v)),
              ),
              SwitchRow(
                title: '仅使用云端中继',
                value: s.relayOnly,
                onChanged: (v) => save(s.copyWith(relayOnly: v)),
              ),
              SwitchRow(
                title: '端到端加密',
                value: s.enableEncryption,
                onChanged: (v) async {
                  if (v ||
                      await showOsmiumConfirm(
                        context,
                        title: '关闭端到端加密？',
                        message: '后续会话将不再受到端到端加密保护。',
                        destructive: true,
                      )) {
                    await save(app.settings.copyWith(enableEncryption: v));
                  }
                },
              ),
            ],
          ),
          6 => _devices(app, s),
          _ => SettingsGroup(
            children: [
              SettingsRow(
                title: 'Osmium',
                trailing: FutureBuilder(
                  future: _version,
                  builder: (_, v) => Text(v.data ?? ''),
                ),
              ),
              SettingsRow(
                title: '源代码',
                trailing: OsmiumButton(
                  controlSize: ControlSize.regular,
                  secondary: true,
                  onPressed: () => ref
                      .read(platformBridgeProvider)
                      .openExternalUrl(
                        'https://github.com/OsmiumRemote/Osmium',
                      ),
                  child: const Text('GitHub'),
                ),
              ),
            ],
          ),
        },
      ],
    );
  }

  Widget _video(AppController app, OsmiumSettings s) {
    final selected = (s.desiredWidth, s.desiredHeight);
    final resolutions = {
      (1280, 720),
      (1920, 1080),
      (2560, 1440),
      (3840, 2160),
      selected,
    };
    final rates = {...OsmiumConstants.fpsPresets, s.desiredFps}.toList()
      ..sort();
    return SettingsGroup(
      children: [
        PopupRow(
          title: '分辨率',
          value: selected,
          options: {
            for (final (w, h) in resolutions) (w, h): '$w × $h',
            (-1, -1): '自定义…',
          },
          onChanged: (v) async {
            if (v.$1 > 0) {
              await app.updateSettings(
                s.copyWith(desiredWidth: v.$1, desiredHeight: v.$2),
              );
              return;
            }
            final value = await showOsmiumTextInput(
              context,
              title: '自定义分辨率',
              initial: '${selected.$1}×${selected.$2}',
            );
            if (!mounted || value == null) return;
            final m = RegExp(r'^(\d{3,4})\s*[x×]\s*(\d{3,4})$')
                .firstMatch(value);
            final w = int.tryParse(m?[1] ?? '');
            final h = int.tryParse(m?[2] ?? '');
            if (w == null ||
                h == null ||
                w < 320 ||
                w > 7680 ||
                h < 240 ||
                h > 4320 ||
                w.isOdd ||
                h.isOdd) {
              OsmiumToast.show(context, '请输入有效的偶数分辨率，如 1920×1080');
              return;
            }
            await app.updateSettings(
              app.settings.copyWith(desiredWidth: w, desiredHeight: h),
            );
          },
        ),
        PopupRow(
          title: '帧率',
          value: s.desiredFps,
          options: {for (final v in rates) v: '$v FPS', -1: '自定义…'},
          onChanged: (v) async {
            if (v < 0) {
              final text = await showOsmiumTextInput(
                context,
                title: '自定义帧率',
                initial: '${s.desiredFps}',
                maxLength: 3,
              );
              if (!mounted || text == null) return;
              final parsed = int.tryParse(text);
              if (parsed == null ||
                  parsed < OsmiumConstants.minStreamFps ||
                  parsed > OsmiumConstants.maxStreamFps) {
                OsmiumToast.show(context, '请输入 10–240 FPS');
                return;
              }
              v = parsed;
            }
            await app.updateSettings(app.settings.copyWith(desiredFps: v));
          },
        ),
        SwitchRow(
          title: '自动码率',
          value: s.autoBitrate,
          onChanged: (v) => app.updateSettings(s.copyWith(autoBitrate: v)),
        ),
        SettingsRow(
          title: '码率',
          trailing: OsmiumButton(
            controlSize: ControlSize.regular,
            secondary: true,
            onPressed: s.autoBitrate
                ? null
                : () async {
                    final text = await showOsmiumTextInput(
                      context,
                      title: '码率 (Mbps)',
                      initial: '${s.desiredBitrateKbps ~/ 1000}',
                    );
                    if (!mounted || text == null) return;
                    final value = int.tryParse(text);
                    if (value == null || value < 1 || value > 500) {
                      OsmiumToast.show(context, '请输入 1–500 Mbps');
                      return;
                    }
                    await app.updateSettings(
                      app.settings.copyWith(desiredBitrateKbps: value * 1000),
                    );
                  },
            child: Text('${s.streamBitrateKbps ~/ 1000} Mbps'),
          ),
        ),
        PopupRow(
          title: '编码格式',
          value: s.codecPref,
          options: {
            VideoCodecPref.auto: '自动',
            VideoCodecPref.h264: 'H.264',
            VideoCodecPref.hevc: 'HEVC',
            if (_supportsAv1 || s.codecPref == VideoCodecPref.av1)
              VideoCodecPref.av1: _supportsAv1 ? 'AV1' : 'AV1（不可用）',
          },
          onChanged: (v) => app.updateSettings(s.copyWith(codecPref: v)),
        ),
        PopupRow(
          title: '窗口模式',
          value: s.sessionWindowMode,
          options: const {
            SessionWindowMode.windowed: '窗口',
            SessionWindowMode.fullScreen: '全屏',
          },
          onChanged: (v) =>
              app.updateSettings(s.copyWith(sessionWindowMode: v)),
        ),
        PopupRow(
          title: '性能统计',
          value: s.osdLevel,
          options: const {
            OsdLevel.off: '关闭',
            OsdLevel.compact: '简洁',
            OsdLevel.standard: '标准',
            OsdLevel.detailed: '详细',
          },
          onChanged: (v) => app.updateSettings(s.copyWith(osdLevel: v)),
        ),
      ],
    );
  }

  Widget _devices(AppController app, OsmiumSettings s) => SettingsGroup(
    children: [
      SwitchRow(
        title: '在侧边栏显示同账户设备',
        value: s.showSidebarDevices,
        onChanged: (v) => app.updateSettings(s.copyWith(showSidebarDevices: v)),
      ),
      if (app.isLoggedIn) ...[
        SettingsRow(
          title: '账户设备',
          trailing: OsmiumButton(
            controlSize: ControlSize.regular,
            onPressed: app.refreshingDevices
                ? null
                : () => app.refreshAccountDevices(),
            child: const Text('刷新'),
          ),
        ),
        for (final d in app.accountDevices.where(
          (d) =>
              DeviceIdentity.normalizeDeviceId(d.deviceId) !=
              app.identity.deviceId,
        ))
          SwitchRow(
            title: d.displayName,
            value: !s.hiddenSidebarDeviceIds.contains(
              DeviceIdentity.normalizeDeviceId(d.deviceId),
            ),
            onChanged: s.showSidebarDevices
                ? (show) {
                    final id = DeviceIdentity.normalizeDeviceId(d.deviceId);
                    final hidden = app.settings.hiddenSidebarDeviceIds.toSet();
                    show ? hidden.remove(id) : hidden.add(id);
                    app.updateSettings(
                      app.settings.copyWith(
                        hiddenSidebarDeviceIds: hidden.toList(),
                      ),
                    );
                  }
                : null,
          ),
      ] else
        SettingsRow(
          title: '账户设备',
          trailing: OsmiumButton(
            controlSize: ControlSize.regular,
            onPressed: () =>
                ShellScope.of(context).navigate(ShellDestination.account),
            child: const Text('登录'),
          ),
        ),
    ],
  );
}
