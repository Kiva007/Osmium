import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:macos_ui/macos_ui.dart';

import '../../core/models/device_identity.dart';
import '../../services/session/remote_session_controller.dart';
import '../../state/app_controller.dart';
import '../shell/shell_scope.dart';
import '../theme/osmium_mac_theme.dart';
import '../widgets/osmium_card.dart';
import '../widgets/osmium_dialogs.dart';
import '../widgets/osmium_page.dart';

class ConnectPage extends ConsumerStatefulWidget {
  const ConnectPage({super.key});

  @override
  ConsumerState<ConnectPage> createState() => _ConnectPageState();
}

class _ConnectPageState extends ConsumerState<ConnectPage> {
  final _id = TextEditingController();
  final _code = TextEditingController();
  bool _obscure = true;
  String? _error;

  @override
  void dispose() {
    _id.dispose();
    _code.dispose();
    super.dispose();
  }

  void _connect() {
    final app = ref.read(appControllerProvider);
    final scope = ShellScope.of(context);
    if (!app.isLoggedIn) {
      scope.navigate(ShellDestination.account);
      return;
    }
    final id = DeviceIdentity.normalizeDeviceId(_id.text);
    final peer = app.findAccountDevice(id);
    final code = DeviceIdentity.normalizeAccessCode(_code.text);
    if (id.length != 9 || id == app.identity.deviceId) {
      setState(() => _error = '请输入其他设备的 9 位设备码');
      return;
    }
    setState(() => _error = null);
    scope.openSession(
      SessionConnectRequest(
        targetDeviceId: id,
        targetDeviceName:
            peer?.displayName ?? DeviceIdentity.formatDeviceId(id),
        accessCode: code,
        sameAccount: peer != null && code.isEmpty,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final app = ref.watch(appControllerProvider);
    return OsmiumPage(
      title: '开始协助',
      children: [
        OsmiumCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (!app.isLoggedIn) ...[
                SettingsRow(
                  title: '登录后连接远程设备',
                  icon: CupertinoIcons.person_crop_circle,
                  trailing: PushButton(
                    controlSize: ControlSize.regular,
                    child: const Text('登录'),
                    onPressed: () =>
                        ShellScope.of(context)
                            .navigate(ShellDestination.account),
                  ),
                ),
                const SizedBox(height: 12),
              ],
              Text('伙伴设备', style: MacosTheme.of(context).typography.title2),
              const SizedBox(height: 14),
              Row(
                children: [
                  Expanded(
                    child: MacosTextField(
                      controller: _id,
                      placeholder: '设备码',
                      inputFormatters: [
                        FilteringTextInputFormatter.allow(RegExp(r'[0-9 ]')),
                        LengthLimitingTextInputFormatter(11),
                      ],
                      onSubmitted: (_) => _connect(),
                      style: const TextStyle(
                        fontFeatures: OsmiumMacTheme.tabular,
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: MacosTextField(
                      controller: _code,
                      placeholder: '访问码',
                      obscureText: _obscure,
                      onSubmitted: (_) => _connect(),
                      suffix: MacosIconButton(
                        icon: MacosIcon(
                          _obscure
                              ? CupertinoIcons.eye
                              : CupertinoIcons.eye_slash,
                          size: 16,
                        ),
                        onPressed: () => setState(() => _obscure = !_obscure),
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  PushButton(
                    controlSize: ControlSize.large,
                    onPressed: _connect,
                    child: const Text('连接'),
                  ),
                ],
              ),
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(
                    _error!,
                    style: const TextStyle(color: OsmiumMacTheme.danger),
                  ),
                ),
            ],
          ),
        ),
        SectionHeader(
          '最近连接',
          trailing: app.history.isEmpty
              ? null
              : PushButton(
                  controlSize: ControlSize.small,
                  secondary: true,
                  child: const Text('清空'),
                  onPressed: () async {
                    if (await showOsmiumConfirm(
                      context,
                      title: '清空最近连接？',
                      destructive: true,
                    )) {
                      await app.clearConnectionHistory();
                    }
                  },
                ),
        ),
        if (app.history.isEmpty)
          const EmptyState(icon: CupertinoIcons.clock, title: '暂无连接记录')
        else
          Wrap(
            spacing: 12,
            runSpacing: 12,
            children: [
              for (final entry in app.history)
                SizedBox(
                  width: 235,
                  child: OsmiumCard(
                    onTap: () {
                      _id.text = DeviceIdentity.formatDeviceId(entry.deviceId);
                      _code.clear();
                      if (app.findAccountDevice(entry.deviceId) != null) {
                        _connect();
                      }
                    },
                    child: Row(
                      children: [
                        const MacosIcon(CupertinoIcons.desktopcomputer),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                entry.deviceName,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                              Text(
                                DeviceIdentity.formatDeviceId(entry.deviceId),
                                style: TextStyle(
                                  fontFeatures: OsmiumMacTheme.tabular,
                                  color: OsmiumMacTheme.secondaryText(context),
                                ),
                              ),
                            ],
                          ),
                        ),
                        MacosIconButton(
                          icon: const MacosIcon(CupertinoIcons.xmark, size: 14),
                          onPressed: () =>
                              app.removeHistoryEntry(entry.deviceId),
                        ),
                      ],
                    ),
                  ),
                ),
            ],
          ),
      ],
    );
  }
}
