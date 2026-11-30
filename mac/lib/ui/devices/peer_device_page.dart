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
import 'device_hero.dart';

/// Mirrors the Windows PeerDevicePage: header, active-session banner,
/// wallpaper hero with action dock, and the OS / IP / last-active strip.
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
    if (action != 'wake' &&
        !await showOsmiumConfirm(
          context,
          title: '$label「${device.displayName}」？',
          confirmLabel: label,
          destructive: true,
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
    final hostStreaming = app.host.streaming;
    final canConnect = !hostStreaming && d.isOnline && d.allowRemote;
    final controlled = d.isBeingControlled;
    final uid = app.account?.userId ?? '';
    final selfController =
        uid.isNotEmpty &&
        (d.controllerUserId ?? '').toLowerCase() == uid.toLowerCase();
    final supportsPower = d.isComputerDevice && d.allowRemotePower;
    final canPower = !hostStreaming && app.isLoggedIn;

    void connect(bool viewOnly) => ShellScope.of(context).openSession(
      SessionConnectRequest(
        targetDeviceId: deviceId,
        targetDeviceName: d.displayName,
        sameAccount: true,
        viewOnly: viewOnly,
      ),
    );
    Future<void> disconnect() async {
      app.forceDisconnectDevice(deviceId);
      await app.refreshAccountDevices();
    }

    Future<void> blacklist() async {
      if (selfController) return;
      app.signaling.sendBlacklistUser(deviceId);
      await app.refreshAccountDevices();
    }

    Future<void> rename() async {
      final name = await showOsmiumTextInput(
        context,
        title: '重命名设备',
        initial: d.displayName,
        maxLength: 32,
      );
      if (name == null || name.isEmpty) return;
      final ok = await app.renameRemoteDevice(deviceId, name);
      if (!ok && context.mounted) OsmiumToast.show(context, '重命名失败');
    }

    void copyId() => Clipboard.setData(
      ClipboardData(text: DeviceIdentity.formatDeviceId(deviceId)),
    );

    String? title;
    if (controlled) {
      String pick(List<String?> names, String fallback) => names
          .map((n) => n?.trim() ?? '')
          .firstWhere((n) => n.isNotEmpty, orElse: () => fallback);
      final controllerId = d.controllerDeviceId ?? '';
      final who = selfController
          ? pick([
              app.findAccountDevice(controllerId)?.displayName,
              d.controllerDeviceName,
            ], DeviceIdentity.formatDeviceId(controllerId))
          : pick([d.controllerUserName, d.controllerDeviceName], '远控用户');
      final whom = selfController
          ? d.displayName
          : pick([d.hostDisplayName], d.displayName);
      title = '$who正在远控$whom';
    }

    return OsmiumPage(
      title: '设备',
      spacing: 18,
      children: [
        DeviceHeader(
          name: d.displayName,
          subtitle: DeviceIdentity.formatDeviceId(deviceId),
          online: d.isOnline,
          controlled: controlled,
          menu: [
            MacosPulldownMenuItem(
              title: const Text('远程控制'),
              enabled: canConnect,
              onTap: () => connect(false),
            ),
            MacosPulldownMenuItem(
              title: const Text('仅观看'),
              enabled: canConnect,
              onTap: () => connect(true),
            ),
            const MacosPulldownMenuDivider(),
            MacosPulldownMenuItem(
              title: const Text('重命名设备'),
              enabled: !hostStreaming,
              onTap: rename,
            ),
            MacosPulldownMenuItem(title: const Text('复制识别码'), onTap: copyId),
            MacosPulldownMenuItem(
              title: const Text('刷新'),
              onTap: app.refreshAccountDevices,
            ),
          ],
        ),
        if (title != null)
          OsmiumCard(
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
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontWeight: FontWeight.w600),
                      ),
                      if (d.controllerDeviceId?.isNotEmpty == true)
                        Text(
                          DeviceIdentity.formatDeviceId(d.controllerDeviceId!),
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
                  onPressed: disconnect,
                  child: const Text('立即断开'),
                ),
                if (!selfController)
                  OsmiumButton(
                    secondary: true,
                    onPressed: blacklist,
                    child: const Text('拉黑控制方'),
                  ),
              ],
            ),
          ),
        DeviceHero(
          wallpaper: app.wallpaperPathFor(deviceId),
          overlayTitle: title,
          overlaySince: d.sessionStartedAt > 0
              ? DateTime.fromMillisecondsSinceEpoch(d.sessionStartedAt)
              : null,
          actions: [
            DockAction(
              CupertinoIcons.desktopcomputer,
              '远程控制',
              canConnect ? () => connect(false) : null,
            ),
            DockAction(
              CupertinoIcons.eye,
              '仅观看',
              canConnect ? () => connect(true) : null,
            ),
            if (supportsPower && !d.isOnline)
              DockAction(
                CupertinoIcons.power,
                '远程开机',
                canPower && d.wolMacs.isNotEmpty
                    ? () => _power(context, app, d, 'wake', '远程开机')
                    : null,
              ),
            if (supportsPower && d.isOnline) ...[
              DockAction(
                CupertinoIcons.arrow_clockwise,
                '远程重启',
                canPower
                    ? () => _power(context, app, d, 'restart', '远程重启')
                    : null,
              ),
              DockAction(
                CupertinoIcons.power,
                '远程关机',
                canPower
                    ? () => _power(context, app, d, 'shutdown', '远程关机')
                    : null,
                danger: true,
              ),
            ],
            DockAction(
              CupertinoIcons.xmark_circle,
              '立即断开',
              controlled ? disconnect : null,
            ),
            if (!(controlled && selfController))
              DockAction(
                CupertinoIcons.nosign,
                '拉黑控制方',
                controlled ? blacklist : null,
              ),
          ],
          more: [
            MacosPulldownMenuItem(
              title: const Text('重命名设备'),
              enabled: !hostStreaming,
              onTap: rename,
            ),
            MacosPulldownMenuItem(title: const Text('复制识别码'), onTap: copyId),
            MacosPulldownMenuItem(
              title: const Text('刷新'),
              onTap: app.refreshAccountDevices,
            ),
            const MacosPulldownMenuDivider(),
            MacosPulldownMenuItem(
              title: const Text('已登录设备'),
              onTap: () =>
                  ShellScope.of(context).navigate(ShellDestination.account),
            ),
          ],
        ),
        OsmiumCard(
          child: Row(
            children: [
              _Meta('操作系统', d.osVersion.isEmpty ? '-' : d.osVersion),
              _Meta('最近登录IP', d.lastIp.isEmpty ? '-' : d.lastIp),
              _Meta('最近活跃时间', _formatTime(d.lastActiveAt)),
            ],
          ),
        ),
      ],
    );
  }
}

String _formatTime(int raw) {
  if (raw <= 0) return '-';
  // The server sends milliseconds; ISO strings are parsed to seconds.
  final t = DateTime.fromMillisecondsSinceEpoch(
    raw < 100000000000 ? raw * 1000 : raw,
  );
  String two(int n) => n.toString().padLeft(2, '0');
  return '${t.year}-${two(t.month)}-${two(t.day)} '
      '${two(t.hour)}:${two(t.minute)}:${two(t.second)}';
}

class _Meta extends StatelessWidget {
  const _Meta(this.label, this.value);

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    return Expanded(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 4,
        children: [
          Text(
            label,
            style: TextStyle(
              fontSize: 12,
              color: OsmiumMacTheme.secondaryText(context),
            ),
          ),
          Text(
            value,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w500),
          ),
        ],
      ),
    );
  }
}
