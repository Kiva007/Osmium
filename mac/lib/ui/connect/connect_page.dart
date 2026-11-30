import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:macos_glass/macos_glass.dart';
import 'package:macos_ui/macos_ui.dart';

import '../../core/models/device_identity.dart';
import '../../services/session/remote_session_controller.dart';
import '../../state/app_controller.dart';
import '../devices/local_access_card.dart';
import '../shell/shell_scope.dart';
import '../theme/osmium_mac_theme.dart';
import '../widgets/glass_focus.dart';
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
    if (code.isEmpty && peer == null) {
      setState(() => _error = '请输入伙伴设备的验证码');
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
    final headline = MacosTheme.of(context).typography.headline;
    return OsmiumPage(
      title: '开始协助',
      children: [
        LocalAccessCard(app: app),
        OsmiumCard(
          padding: const EdgeInsets.all(18),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 14,
            children: [
              Row(
                children: [
                  Expanded(child: Text('伙伴设备', style: headline)),
                  if (!app.isLoggedIn)
                    OsmiumButton(
                      controlSize: ControlSize.regular,
                      secondary: true,
                      onPressed: () =>
                          ShellScope.of(context)
                              .navigate(ShellDestination.account),
                      child: const Text('登录'),
                    ),
                ],
              ),
              Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                spacing: 10,
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      spacing: 5,
                      children: [
                        const Text('伙伴设备码'),
                        GlassTextField(
                          controller: _id,
                          placeholder: '000 000 000',
                          inputFormatters: [
                            FilteringTextInputFormatter.allow(
                              RegExp(r'[0-9 ]'),
                            ),
                            LengthLimitingTextInputFormatter(11),
                          ],
                          onSubmitted: (_) => _connect(),
                        ),
                      ],
                    ),
                  ),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      spacing: 5,
                      children: [
                        const Text('验证码'),
                        MacosTextField(
                          controller: _code,
                          obscureText: _obscure,
                          onSubmitted: (_) => _connect(),
                          suffix: MacosIconButton(
                            icon: MacosIcon(
                              _obscure
                                  ? CupertinoIcons.eye
                                  : CupertinoIcons.eye_slash,
                              size: 15,
                            ),
                            onPressed: () =>
                                setState(() => _obscure = !_obscure),
                          ),
                        ),
                      ],
                    ),
                  ),
                  GlassFocus(
                    onActivate: _connect,
                    child: GlassButton(
                      style: GlassButtonStyle.primary,
                      onPressed: _connect,
                      child: const Text('连接'),
                    ),
                  ),
                ],
              ),
              if (_error case final error?)
                Text(
                  error,
                  style: const TextStyle(color: OsmiumMacTheme.danger),
                ),
              Container(height: 1, color: OsmiumMacTheme.divider(context)),
              Row(
                children: [
                  Expanded(child: Text('最近连接', style: headline)),
                  if (app.history.isNotEmpty)
                    OsmiumButton(
                      controlSize: ControlSize.small,
                      secondary: true,
                      onPressed: () async {
                        if (await showOsmiumConfirm(
                          context,
                          title: '清空最近连接？',
                          destructive: true,
                        )) {
                          await app.clearConnectionHistory();
                        }
                      },
                      child: const Text('清空'),
                    ),
                ],
              ),
              if (app.history.isEmpty)
                Text(
                  '暂无连接记录',
                  style: TextStyle(
                    color: OsmiumMacTheme.secondaryText(context),
                  ),
                )
              else
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final entry in app.history)
                      SizedBox(
                        width: 172,
                        child: OsmiumCard(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 4,
                          ),
                          onTap: () {
                            _id.text = DeviceIdentity.formatDeviceId(
                              entry.deviceId,
                            );
                            _code.clear();
                            if (app.findAccountDevice(entry.deviceId) != null) {
                              _connect();
                            }
                          },
                          child: Row(
                            spacing: 6,
                            children: [
                              const MacosIcon(
                                CupertinoIcons.desktopcomputer,
                                size: 15,
                              ),
                              Expanded(
                                child: MacosTooltip(
                                  message: DeviceIdentity.formatDeviceId(
                                    entry.deviceId,
                                  ),
                                  child: Text(
                                    entry.deviceName,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                              ),
                              MacosIconButton(
                                icon: const MacosIcon(
                                  CupertinoIcons.xmark,
                                  size: 12,
                                ),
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
          ),
        ),
      ],
    );
  }
}
