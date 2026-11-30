import 'package:flutter/cupertino.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:macos_ui/macos_ui.dart';

import '../../services/signaling/signaling_client.dart';
import '../../core/models/device_identity.dart';
import '../../state/app_controller.dart';
import '../shell/shell_scope.dart';
import '../theme/osmium_mac_theme.dart';
import '../widgets/glass_focus.dart';
import '../widgets/osmium_card.dart';
import '../widgets/osmium_dialogs.dart';
import '../widgets/osmium_page.dart';
import 'device_hero.dart';

/// Mirrors the Windows RemoteHomePage: header, wallpaper hero with the host
/// dock, and the quick-launch shortcut box.
class LocalDevicePage extends ConsumerStatefulWidget {
  const LocalDevicePage({super.key});

  @override
  ConsumerState<LocalDevicePage> createState() => _LocalDevicePageState();
}

class _LocalDevicePageState extends ConsumerState<LocalDevicePage> {
  late final _wallpaper = ref
      .read(platformBridgeProvider)
      .desktopWallpaperPath();

  @override
  Widget build(BuildContext context) {
    final app = ref.watch(appControllerProvider);
    final host = app.host;
    final s = app.settings;
    final shell = ShellScope.of(context);
    void assist() => shell.navigate(ShellDestination.connect);
    void hostSettings() => shell.navigate(ShellDestination.hostSettings);

    return OsmiumPage(
      title: '本机',
      spacing: 18,
      children: [
        ListenableBuilder(
          listenable: host,
          builder: (context, _) => DeviceHeader(
            name: app.initialized ? app.identity.deviceName : '—',
            online: app.signalingState == SignalingConnectionState.connected,
            controlled: host.streaming,
            menu: [
              MacosPulldownMenuItem(title: const Text('打开远程协助'), onTap: assist),
              MacosPulldownMenuItem(
                title: const Text('采集与安全'),
                onTap: hostSettings,
              ),
              MacosPulldownMenuItem(
                title: const Text('重命名设备'),
                enabled: app.initialized,
                onTap: () async {
                  final name = await showOsmiumTextInput(
                    context,
                    title: '重命名设备',
                    initial: app.identity.deviceName,
                    maxLength: 32,
                  );
                  if (name != null) await app.renameSelf(name);
                },
              ),
              const MacosPulldownMenuDivider(),
              MacosPulldownMenuItem(
                title: Text(host.enabled ? '关闭允许远程协助' : '开启允许远程协助'),
                enabled: app.initialized && !host.changing,
                onTap: () => host.setEnabled(!host.enabled),
              ),
              MacosPulldownMenuItem(
                title: const Text('重新连接设备'),
                onTap: app.retrySignaling,
              ),
            ],
          ),
        ),
        ListenableBuilder(
          listenable: host,
          builder: (context, _) {
            final request = host.controllerRequest;
            if (!host.streaming || request == null) {
              return const SizedBox.shrink();
            }
            final canBlock =
                app.isLoggedIn &&
                (request.controllerUserId ?? '').isNotEmpty &&
                !app.isSameAccountController(request);
            return OsmiumCard(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
              child: Row(
                spacing: 8,
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      spacing: 2,
                      children: [
                        Text(
                          _headline(app, request),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontWeight: FontWeight.w600),
                        ),
                        Text(
                          DeviceIdentity.formatDeviceId(request.clientId),
                          style: TextStyle(
                            fontSize: 13,
                            color: OsmiumMacTheme.secondaryText(context),
                          ),
                        ),
                      ],
                    ),
                  ),
                  OsmiumButton(
                    secondary: true,
                    onPressed: host.disconnect,
                    child: const Text('立即断开'),
                  ),
                  if (canBlock)
                    OsmiumButton(
                      secondary: true,
                      onPressed: app.blacklistHostController,
                      child: const Text('拉黑控制方'),
                    ),
                ],
              ),
            );
          },
        ),
        FutureBuilder(
          future: _wallpaper,
          builder: (context, wallpaper) => ListenableBuilder(
            listenable: host,
            builder: (context, _) => DeviceHero(
              wallpaper: wallpaper.data,
              overlayTitle: switch (host.controllerRequest) {
                final request? when host.streaming => _headline(app, request),
                _ when host.streaming => '本地被控中',
                _ => null,
              },
              overlaySince: host.streamingSince,
              actions: [
                s.hostAllowInputControl
                    ? DockAction(
                        CupertinoIcons.keyboard,
                        '键鼠可控',
                        () => app.updateSettings(
                          s.copyWith(hostAllowInputControl: false),
                        ),
                      )
                    : DockAction(
                        CupertinoIcons.eye,
                        '观看模式',
                        () => app.updateSettings(
                          s.copyWith(hostAllowInputControl: true),
                        ),
                      ),
                DockAction(
                  s.hostCaptureAudio
                      ? CupertinoIcons.speaker_2
                      : CupertinoIcons.speaker_slash,
                  s.hostCaptureAudio ? '声音开启' : '声音关闭',
                  () => app.updateSettings(
                    s.copyWith(hostCaptureAudio: !s.hostCaptureAudio),
                  ),
                ),
                DockAction(
                  CupertinoIcons.slider_horizontal_3,
                  '采集参数',
                  hostSettings,
                ),
                DockAction(
                  CupertinoIcons.bolt_horizontal_circle,
                  '远程协助',
                  assist,
                ),
              ],
              more: [
                MacosPulldownMenuItem(
                  title: const Text('切换接入确认弹窗'),
                  enabled: !host.streaming,
                  onTap: () async {
                    final on = !s.requireApprovalDialog;
                    await app.updateSettings(
                      s.copyWith(requireApprovalDialog: on),
                    );
                    if (context.mounted) {
                      OsmiumToast.show(context, on ? '已开启接入确认弹窗' : '已关闭接入确认弹窗');
                    }
                  },
                ),
                MacosPulldownMenuItem(
                  title: const Text('手柄映射'),
                  onTap: () => shell.navigate(ShellDestination.gamepad),
                ),
                const MacosPulldownMenuDivider(),
                MacosPulldownMenuItem(
                  title: const Text('设置'),
                  onTap: () => shell.navigate(ShellDestination.settings),
                ),
              ],
            ),
          ),
        ),
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 10,
          children: [
            const Text(
              '快速启动',
              style: TextStyle(fontSize: 15, fontWeight: FontWeight.w500),
            ),
            _DashedShortcut(
              icon: CupertinoIcons.plus_circle,
              label: '开始远程协助',
              onTap: assist,
            ),
          ],
        ),
      ],
    );
  }
}

/// Windows `HostSessionActiveInfo` naming: device names within one account,
/// account names across accounts.
String _headline(AppController app, IncomingConnectEvent request) {
  String pick(String? value, String fallback) =>
      value == null || value.trim().isEmpty ? fallback : value.trim();
  final localName = app.identity.deviceName;
  final rawController = pick(request.controllerDeviceName, request.clientName);
  if (app.isSameAccountController(request)) {
    final who = pick(
      app.findAccountDevice(request.clientId)?.displayName,
      rawController,
    );
    return '$who正在远控$localName';
  }
  final who = pick(request.controllerUserName, request.clientName);
  return '$who正在远控${pick(app.account?.username, localName)}';
}

class _DashedShortcut extends StatelessWidget {
  const _DashedShortcut({
    required this.icon,
    required this.label,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final secondary = OsmiumMacTheme.secondaryText(context);
    return Semantics(
      button: true,
      label: label,
      child: GlassFocus(
        onActivate: onTap,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: onTap,
            child: CustomPaint(
              painter: _DashedRRectPainter(secondary.withValues(alpha: 0.45)),
              child: SizedBox(
                height: 164,
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  spacing: 8,
                  children: [
                    MacosIcon(icon, size: 22, color: secondary),
                    Text(
                      label,
                      style: TextStyle(fontSize: 13, color: secondary),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _DashedRRectPainter extends CustomPainter {
  const _DashedRRectPainter(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.2;
    final outline = Path()
      ..addRRect(
        RRect.fromRectAndRadius(
          Offset.zero & size,
          const Radius.circular(10),
        ).deflate(0.6),
      );
    for (final metric in outline.computeMetrics()) {
      for (var d = 0.0; d < metric.length; d += 8) {
        canvas.drawPath(metric.extractPath(d, d + 5), paint);
      }
    }
  }

  @override
  bool shouldRepaint(_DashedRRectPainter old) => old.color != color;
}
