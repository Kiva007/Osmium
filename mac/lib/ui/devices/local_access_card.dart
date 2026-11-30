import 'dart:async';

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

/// Windows RemoteConnectPage "本设备" card: header with the allow switch, then
/// the device ID on the left and the verify-method / access-code pills plus
/// the share button on the right, all bottom-aligned.
class LocalAccessCard extends StatefulWidget {
  const LocalAccessCard({super.key, required this.app});

  final AppController app;

  @override
  State<LocalAccessCard> createState() => _LocalAccessCardState();
}

class _LocalAccessCardState extends State<LocalAccessCard> {
  bool _visible = false;
  String? _visibleCode;
  int _copyVersion = 0;
  bool _copied = false;

  @override
  Widget build(BuildContext context) {
    final app = widget.app;
    final host = app.host;
    final id = app.identity.deviceId;
    final secondary = OsmiumMacTheme.secondaryText(context);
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
        Future<void> copy() async {
          await Clipboard.setData(
            ClipboardData(
              text:
                  'Osmium设备ID: ${DeviceIdentity.formatDeviceId(id)} | '
                  '远控代码: $code',
            ),
          );
          final version = ++_copyVersion;
          if (!mounted) return;
          setState(() => _copied = true);
          await Future<void>.delayed(const Duration(milliseconds: 1800));
          if (mounted && version == _copyVersion) {
            setState(() => _copied = false);
          }
        }

        final idColumn = Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          spacing: 6,
          children: [
            Text('本设备ID', style: TextStyle(fontSize: 12, color: secondary)),
            Text(
              app.initialized ? DeviceIdentity.formatDeviceId(id) : '—',
              style: const TextStyle(
                fontSize: 26,
                fontWeight: FontWeight.w600,
                height: 1.15,
                fontFeatures: OsmiumMacTheme.tabular,
              ),
            ),
          ],
        );
        final pills = IntrinsicWidth(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            spacing: 8,
            children: [
              _Pill(
                children: [
                  Text(
                    '验证方式：',
                    style: TextStyle(fontSize: 13, color: secondary),
                  ),
                  Expanded(
                    child: MacosPopupButton<int>(
                      value: method,
                      onChanged: host.streaming ? null : setMethod,
                      items: const [
                        MacosPopupMenuItem(value: 0, child: Text('临时验证码直连')),
                        MacosPopupMenuItem(value: 1, child: Text('验证码 + 本机确认')),
                        MacosPopupMenuItem(value: 2, child: Text('使用固定安全代码')),
                      ],
                    ),
                  ),
                ],
              ),
              _Pill(
                children: [
                  Text(
                    '验证码：',
                    style: TextStyle(fontSize: 13, color: secondary),
                  ),
                  Expanded(
                    child: Text(
                      canShare ? (visible ? code : '••••••') : '—',
                      style: const TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                        fontFeatures: OsmiumMacTheme.tabular,
                      ),
                    ),
                  ),
                  _PillIcon(
                    icon: visible
                        ? CupertinoIcons.eye_slash
                        : CupertinoIcons.eye,
                    tooltip: visible ? '隐藏验证码' : '显示验证码',
                    onPressed: canShare
                        ? () => setState(() {
                            _visible = !visible;
                            _visibleCode = code;
                          })
                        : null,
                  ),
                  _PillIcon(
                    icon: CupertinoIcons.arrow_clockwise,
                    tooltip: '刷新验证码',
                    onPressed: canShare && method != 2
                        ? host.refreshCode
                        : null,
                  ),
                ],
              ),
            ],
          ),
        );
        final share = OsmiumButton(
          controlSize: ControlSize.large,
          secondary: true,
          onPressed: canShare ? copy : null,
          child: Text(_copied ? '已复制 ✓' : '复制并分享'),
        );

        return OsmiumCard(
          padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 18),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 18,
            children: [
              Row(
                children: [
                  const Text(
                    '本设备',
                    style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(width: 16),
                  const Text('允许他人远程协助', style: TextStyle(fontSize: 13)),
                  const SizedBox(width: 10),
                  GlassFocus(
                    onActivate: toggle == null
                        ? null
                        : () => toggle(!host.enabled),
                    child: Semantics(
                      label: '允许他人远程协助',
                      child: GlassSwitch(
                        value: host.enabled,
                        onChanged: toggle,
                      ),
                    ),
                  ),
                ],
              ),
              LayoutBuilder(
                builder: (context, constraints) {
                  if (constraints.maxWidth < 560) {
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      spacing: 14,
                      children: [
                        idColumn,
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.end,
                          spacing: 12,
                          children: [pills, share],
                        ),
                      ],
                    );
                  }
                  return Row(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    spacing: 20,
                    children: [
                      Expanded(child: idColumn),
                      pills,
                      share,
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

/// Windows `OsmiumSubtlePillBrush` strip, one control height tall.
class _Pill extends StatelessWidget {
  const _Pill({required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    return Container(
      height: kOsmiumControlHeight,
      padding: const EdgeInsets.only(left: 12, right: 6),
      decoration: BoxDecoration(
        color: OsmiumMacTheme.isDark(context)
            ? const Color(0x16FFFFFF)
            : const Color(0x0B000000),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Row(spacing: 6, children: children),
    );
  }
}

class _PillIcon extends StatelessWidget {
  const _PillIcon({required this.icon, required this.tooltip, this.onPressed});

  final IconData icon;
  final String tooltip;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    return MacosTooltip(
      message: tooltip,
      child: MacosIconButton(
        icon: MacosIcon(
          icon,
          size: 16,
          color: MacosTheme.of(context).typography.body.color,
        ),
        boxConstraints: const BoxConstraints.tightFor(width: 26, height: 26),
        padding: EdgeInsets.zero,
        onPressed: onPressed,
      ),
    );
  }
}
