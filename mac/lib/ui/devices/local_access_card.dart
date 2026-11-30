import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';
import 'package:macos_glass/macos_glass.dart';
import 'package:macos_ui/macos_ui.dart';

import '../../core/models/device_identity.dart';
import '../../state/app_controller.dart';
import '../shell/shell_scope.dart';
import '../theme/osmium_mac_theme.dart';
import '../widgets/glass_focus.dart';
import '../widgets/osmium_card.dart';
import '../widgets/osmium_dialogs.dart';

class LocalAccessCard extends StatefulWidget {
  const LocalAccessCard({super.key, required this.app});

  final AppController app;

  @override
  State<LocalAccessCard> createState() => _LocalAccessCardState();
}

class _LocalAccessCardState extends State<LocalAccessCard> {
  bool _visible = false;
  String? _visibleCode;

  @override
  Widget build(BuildContext context) {
    final app = widget.app;
    final host = app.host;
    final id = app.identity.deviceId;
    final theme = MacosTheme.of(context).typography;
    return ListenableBuilder(
      listenable: host,
      builder: (context, _) {
        final s = app.settings;
        final method = s.useFixedAccessCode && app.fixedAccessCode.isNotEmpty
            ? 2
            : s.requireApprovalDialog
            ? 1
            : 0;
        final canShare = host.enabled && host.controllerName == null;
        final code = method == 2 ? app.fixedAccessCode : host.code;
        final visible = _visible && _visibleCode == code;
        void setMethod(int? next) {
          if (next == null || host.streaming) return;
          if (next == 2 && app.fixedAccessCode.isEmpty) {
            ShellScope.of(context).navigate(ShellDestination.hostSettings);
            return;
          }
          app.updateSettings(
            s.copyWith(
              requireApprovalDialog: next == 1,
              useFixedAccessCode: next == 2,
            ),
          );
        }

        final toggle = app.initialized && !host.changing
            ? host.setEnabled
            : null;
        void activate() => toggle?.call(!host.enabled);
        Future<void> copy() async {
          if (!canShare || host.controllerName != null) return;
          await Clipboard.setData(ClipboardData(text: '设备码：$id\n验证码：$code'));
          if (context.mounted) OsmiumToast.show(context, '已复制连接信息');
        }

        return OsmiumCard(
          padding: const EdgeInsets.all(18),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 14,
            children: [
              Row(
                spacing: 8,
                children: [
                  Expanded(child: Text('本机', style: theme.headline)),
                  const Text('允许远程控制'),
                  GlassFocus(
                    onActivate: toggle == null ? null : activate,
                    child: Semantics(
                      label: '允许远程控制',
                      child: GlassSwitch(
                        value: host.enabled,
                        onChanged: toggle,
                      ),
                    ),
                  ),
                ],
              ),
              Row(
                spacing: 8,
                children: [
                  const Text('验证方式'),
                  MacosPopupButton<int>(
                    value: method,
                    onChanged: host.streaming ? null : setMethod,
                    items: const [
                      MacosPopupMenuItem(value: 0, child: Text('临时验证码直连')),
                      MacosPopupMenuItem(value: 1, child: Text('验证码 + 本机确认')),
                      MacosPopupMenuItem(value: 2, child: Text('使用固定安全代码')),
                    ],
                  ),
                ],
              ),
              LayoutBuilder(
                builder: (context, constraints) {
                  final device = Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    spacing: 4,
                    children: [
                      const Text('设备码'),
                      Text(
                        app.initialized
                            ? DeviceIdentity.formatDeviceId(id)
                            : '—',
                        style: theme.title2.copyWith(
                          fontFeatures: OsmiumMacTheme.tabular,
                        ),
                      ),
                    ],
                  );
                  final credentials = Row(
                    mainAxisSize: MainAxisSize.min,
                    spacing: 7,
                    children: [
                      Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        spacing: 4,
                        children: [
                          const Text('验证码'),
                          Text(
                            canShare ? (visible ? code : '••••••') : '—',
                            style: theme.title2.copyWith(
                              fontFeatures: OsmiumMacTheme.tabular,
                            ),
                          ),
                        ],
                      ),
                      MacosTooltip(
                        message: visible ? '隐藏验证码' : '显示验证码',
                        child: MacosIconButton(
                          icon: MacosIcon(
                            visible
                                ? CupertinoIcons.eye_slash
                                : CupertinoIcons.eye,
                            size: 16,
                          ),
                          onPressed: canShare
                              ? () => setState(() {
                                  _visible = !visible;
                                  _visibleCode = code;
                                })
                              : null,
                        ),
                      ),
                      MacosTooltip(
                        message: '刷新验证码',
                        child: MacosIconButton(
                          icon: const MacosIcon(
                            CupertinoIcons.arrow_clockwise,
                            size: 16,
                          ),
                          onPressed: canShare && method != 2
                              ? host.refreshCode
                              : null,
                        ),
                      ),
                      OsmiumButton(
                        controlSize: ControlSize.regular,
                        secondary: true,
                        onPressed: canShare ? copy : null,
                        child: const Text('复制'),
                      ),
                    ],
                  );
                  if (constraints.maxWidth < 360) {
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      spacing: 12,
                      children: [device, credentials],
                    );
                  }
                  return Row(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    spacing: 16,
                    children: [
                      Expanded(child: device),
                      credentials,
                    ],
                  );
                },
              ),
              if (host.error case final error?)
                Text(
                  error,
                  style: const TextStyle(color: OsmiumMacTheme.danger),
                ),
            ],
          ),
        );
      },
    );
  }
}
