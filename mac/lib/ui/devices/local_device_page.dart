import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:macos_ui/macos_ui.dart';

import '../../core/models/device_identity.dart';
import '../../services/signaling/signaling_client.dart';
import '../../state/app_controller.dart';
import '../shell/shell_scope.dart';
import '../theme/osmium_mac_theme.dart';
import '../widgets/osmium_card.dart';
import '../widgets/osmium_dialogs.dart';
import '../widgets/osmium_page.dart';

class LocalDevicePage extends ConsumerWidget {
  const LocalDevicePage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final app = ref.watch(appControllerProvider);
    final connected = app.signalingState == SignalingConnectionState.connected;
    return OsmiumPage(
      title: app.identity.deviceName,
      children: [
        OsmiumCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Align(
                alignment: Alignment.centerLeft,
                child: StatusPill(
                  label: connected ? '在线' : '离线',
                  color: connected
                      ? OsmiumMacTheme.success
                      : OsmiumMacTheme.secondaryText(context),
                ),
              ),
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 45),
                child: Center(
                  child: Image(
                    image: AssetImage('assets/images/osmium_logo.png'),
                    width: 100,
                    height: 100,
                  ),
                ),
              ),
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                spacing: 8,
                children: [
                  PushButton(
                    controlSize: ControlSize.large,
                    onPressed: () =>
                        ShellScope.of(context)
                            .navigate(ShellDestination.connect),
                    child: const Text('开始协助'),
                  ),
                  PushButton(
                    controlSize: ControlSize.large,
                    secondary: true,
                    onPressed: () async {
                      final name = await showOsmiumTextInput(
                        context,
                        title: '重命名本机',
                        initial: app.identity.deviceName,
                        maxLength: 32,
                      );
                      if (name != null && name.isNotEmpty && context.mounted) {
                        await app.renameSelf(name);
                      }
                    },
                    child: const Text('重命名'),
                  ),
                ],
              ),
            ],
          ),
        ),
        SettingsGroup(
          children: [
            SettingsRow(
              title: '设备码',
              icon: CupertinoIcons.desktopcomputer,
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                spacing: 6,
                children: [
                  Text(
                    app.initialized
                        ? DeviceIdentity.formatDeviceId(app.identity.deviceId)
                        : '—',
                    style: const TextStyle(
                      fontFeatures: OsmiumMacTheme.tabular,
                    ),
                  ),
                  MacosIconButton(
                    icon: const MacosIcon(CupertinoIcons.doc_on_doc, size: 16),
                    onPressed: app.initialized
                        ? () async {
                            await Clipboard.setData(
                              ClipboardData(text: app.identity.deviceId),
                            );
                            if (context.mounted) {
                              OsmiumToast.show(context, '已复制设备码');
                            }
                          }
                        : null,
                  ),
                ],
              ),
            ),
          ],
        ),
      ],
    );
  }
}
