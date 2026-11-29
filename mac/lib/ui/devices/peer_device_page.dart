import 'dart:io';

import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:macos_ui/macos_ui.dart';

import '../../core/models/account_models.dart';
import '../../core/models/device_identity.dart';
import '../../services/session/remote_session_controller.dart';
import '../../state/app_controller.dart';
import '../shell/shell_scope.dart';
import '../theme/osmium_mac_theme.dart';
import '../widgets/osmium_card.dart';
import '../widgets/osmium_dialogs.dart';
import '../widgets/osmium_page.dart';

class PeerDevicePage extends ConsumerWidget {
  const PeerDevicePage({super.key, required this.deviceId});

  final String deviceId;

  Future<void> _power(
    BuildContext context,
    AppController app,
    AccountDeviceDto device,
    String action,
    String label,
  ) async {
    if (!await showOsmiumConfirm(
      context,
      title: '$label「${device.displayName}」？',
      confirmLabel: label,
      destructive: action != 'wake',
    )) {
      return;
    }
    final res = await app.executeRemotePowerAction(device, action);
    if (context.mounted) {
      OsmiumToast.show(context, res.ok ? '已发送$label指令' : res.message);
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final app = ref.watch(appControllerProvider);
    final d = app.findAccountDevice(deviceId);
    if (d == null) {
      return const OsmiumPage(
        title: '设备',
        children: [
          EmptyState(icon: CupertinoIcons.desktopcomputer, title: '设备已移除'),
        ],
      );
    }
    final wallpaper = app.wallpaperPathFor(deviceId);
    final canConnect = d.isOnline && d.allowRemote;
    void connect(bool viewOnly) => ShellScope.of(context).openSession(
      SessionConnectRequest(
        targetDeviceId: deviceId,
        targetDeviceName: d.displayName,
        sameAccount: true,
        viewOnly: viewOnly,
      ),
    );
    return OsmiumPage(
      title: d.displayName,
      children: [
        Row(
          children: [
            StatusPill(
              label: d.isBeingControlled
                  ? '远控中'
                  : d.isOnline
                  ? '在线'
                  : '离线',
              color: d.isBeingControlled
                  ? OsmiumMacTheme.warning
                  : d.isOnline
                  ? OsmiumMacTheme.success
                  : OsmiumMacTheme.secondaryText(context),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                DeviceIdentity.formatDeviceId(deviceId),
                style: const TextStyle(fontFeatures: OsmiumMacTheme.tabular),
              ),
            ),
            MacosPulldownButton(
              icon: CupertinoIcons.ellipsis,
              items: [
                MacosPulldownMenuItem(
                  title: const Text('复制设备码'),
                  onTap: () => Clipboard.setData(ClipboardData(text: deviceId)),
                ),
                MacosPulldownMenuItem(
                  title: const Text('重命名'),
                  onTap: () async {
                    final name = await showOsmiumTextInput(
                      context,
                      title: '重命名设备',
                      initial: d.displayName,
                      maxLength: 32,
                    );
                    if (name != null && name.isNotEmpty) {
                      final ok = await app.renameRemoteDevice(deviceId, name);
                      if (!ok && context.mounted) {
                        OsmiumToast.show(context, '重命名失败');
                      }
                    }
                  },
                ),
                MacosPulldownMenuItem(
                  title: const Text('刷新'),
                  onTap: () => app.refreshAccountDevices(),
                ),
              ],
            ),
          ],
        ),
        ClipRRect(
          borderRadius: BorderRadius.circular(10),
          child: AspectRatio(
            aspectRatio: 2.25,
            child: Stack(
              fit: StackFit.expand,
              children: [
                ColoredBox(
                  color: OsmiumMacTheme.cardFill(context),
                  child: const Center(
                    child: MacosIcon(CupertinoIcons.desktopcomputer, size: 64),
                  ),
                ),
                if (wallpaper != null)
                  Image.file(
                    File(wallpaper),
                    fit: BoxFit.cover,
                    errorBuilder: (_, _, _) => const SizedBox.shrink(),
                  ),
                if (d.isBeingControlled)
                  const ColoredBox(
                    color: Color(0x55000000),
                    child: Center(
                      child: Text(
                        '正在被远程控制',
                        style: TextStyle(
                          color: Color(0xFFFFFFFF),
                          fontSize: 21,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
        OsmiumCard(
          child: Wrap(
            spacing: 10,
            runSpacing: 8,
            children: [
              PushButton(
                controlSize: ControlSize.large,
                onPressed: canConnect ? () => connect(false) : null,
                child: const Text('连接'),
              ),
              PushButton(
                controlSize: ControlSize.large,
                secondary: true,
                onPressed: canConnect ? () => connect(true) : null,
                child: const Text('仅查看'),
              ),
              if (!d.isOnline && d.wolReady)
                PushButton(
                  controlSize: ControlSize.large,
                  secondary: true,
                  onPressed: () => _power(context, app, d, 'wake', '唤醒'),
                  child: const Text('唤醒'),
                ),
              if (d.isOnline && d.allowRemotePower) ...[
                PushButton(
                  controlSize: ControlSize.large,
                  secondary: true,
                  onPressed: () => _power(context, app, d, 'restart', '重启'),
                  child: const Text('重启'),
                ),
                PushButton(
                  controlSize: ControlSize.large,
                  secondary: true,
                  onPressed: () => _power(context, app, d, 'shutdown', '关机'),
                  child: const Text('关机'),
                ),
              ],
              if (d.isBeingControlled)
                PushButton(
                  controlSize: ControlSize.large,
                  secondary: true,
                  onPressed: () async {
                    if (await showOsmiumConfirm(
                      context,
                      title: '断开当前远程会话？',
                      confirmLabel: '断开',
                    )) {
                      app.forceDisconnectDevice(deviceId);
                    }
                  },
                  child: const Text('断开远控'),
                ),
            ],
          ),
        ),
        SettingsGroup(
          children: [
            SettingsRow(
              title: '系统',
              trailing: Text(d.osVersion.isEmpty ? '—' : d.osVersion),
            ),
            SettingsRow(
              title: 'IP',
              trailing: Text(d.lastIp.isEmpty ? '—' : d.lastIp),
            ),
          ],
        ),
      ],
    );
  }
}
