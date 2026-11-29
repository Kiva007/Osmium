import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:macos_ui/macos_ui.dart';

import '../../services/engine/platform_bridge.dart';
import '../../state/app_controller.dart';
import '../theme/osmium_mac_theme.dart';
import '../widgets/osmium_card.dart';
import '../widgets/osmium_page.dart';

class GamepadPage extends ConsumerStatefulWidget {
  const GamepadPage({super.key});

  @override
  ConsumerState<GamepadPage> createState() => _GamepadPageState();
}

class _GamepadPageState extends ConsumerState<GamepadPage> {
  final _states = <int, NativeGamepadEvent>{};
  List<GamepadInfo> _devices = [];
  int _selected = 0;
  StreamSubscription<NativeInputEvent>? _sub;

  @override
  void initState() {
    super.initState();
    _sub = ref.read(platformBridgeProvider).events.listen((e) {
      if (e is! NativeGamepadEvent || !mounted) return;
      final known = _states.containsKey(e.controllerIndex);
      setState(() {
        if (e.connected) {
          _states[e.controllerIndex] = e;
        } else {
          _states.remove(e.controllerIndex);
        }
      });
      if (known != e.connected) unawaited(_refresh());
    });
    unawaited(_refresh());
  }

  Future<void> _refresh() async {
    final devices = await ref.read(platformBridgeProvider).listGamepads();
    if (!mounted) return;
    setState(() {
      _devices = devices;
      if (!devices.any((d) => d.index == _selected)) {
        _selected = devices.firstOrNull?.index ?? 0;
      }
    });
  }

  @override
  void dispose() {
    _sub?.cancel();
    super.dispose();
  }

  Widget _button(BuildContext context, String label, bool pressed) => Container(
    width: 38,
    height: 32,
    alignment: Alignment.center,
    decoration: BoxDecoration(
      color: pressed
          ? OsmiumMacTheme.brand(context)
          : OsmiumMacTheme.cardFill(context),
      border: Border.all(color: OsmiumMacTheme.cardStroke(context)),
      borderRadius: BorderRadius.circular(8),
    ),
    child: Text(
      label,
      style: pressed ? const TextStyle(color: Color(0xFFFFFFFF)) : null,
    ),
  );

  Widget _stick(BuildContext context, int x, int y, bool pressed) => Container(
    height: 56,
    width: 56,
    decoration: BoxDecoration(
      shape: BoxShape.circle,
      border: Border.all(color: OsmiumMacTheme.secondaryText(context)),
    ),
    child: Align(
      alignment: Alignment(
        (x / 32767).clamp(-1, 1) * .85,
        (-y / 32767).clamp(-1, 1) * .85,
      ),
      child: Container(
        width: 16,
        height: 16,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: pressed
              ? OsmiumMacTheme.brand(context)
              : OsmiumMacTheme.secondaryText(context),
        ),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final app = ref.watch(appControllerProvider);
    final s = app.settings;
    final state = _states[_selected];
    Widget key(String text, int mask) =>
        _button(context, text, (state?.buttonsMask ?? 0) & mask != 0);
    return OsmiumPage(
      title: '手柄映射',
      children: [
        SettingsGroup(
          children: [
            if (_devices.isNotEmpty)
              PopupRow(
                title: '手柄',
                value: _selected,
                options: {for (final d in _devices) d.index: d.name},
                onChanged: (v) => setState(() => _selected = v),
              ),
            SettingsRow(
              title: _devices.isEmpty ? '未检测到手柄' : '已连接 ${_devices.length} 个手柄',
              trailing: PushButton(
                controlSize: ControlSize.regular,
                secondary: true,
                onPressed: _refresh,
                child: const Text('刷新'),
              ),
            ),
          ],
        ),
        if (_devices.isNotEmpty)
          OsmiumCard(
            child: Column(
              children: [
                Row(
                  children: [
                    Expanded(
                      child: ProgressBar(
                        value: (state?.leftTrigger ?? 0) / 255 * 100,
                      ),
                    ),
                    const SizedBox(width: 60),
                    Expanded(
                      child: ProgressBar(
                        value: (state?.rightTrigger ?? 0) / 255 * 100,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [key('LB', 0x100), key('RB', 0x200)],
                ),
                const SizedBox(height: 14),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceAround,
                  children: [
                    Column(
                      children: [
                        key('↑', 1),
                        Row(children: [key('←', 4), key('↓', 2), key('→', 8)]),
                      ],
                    ),
                    Column(
                      children: [
                        key('◎', 0x400),
                        Row(children: [key('−', 0x20), key('+', 0x10)]),
                      ],
                    ),
                    Column(
                      children: [
                        key(s.swapFaceButtons ? 'X' : 'Y', 0x8000),
                        Row(
                          children: [
                            key(s.swapFaceButtons ? 'Y' : 'X', 0x4000),
                            key(s.swapFaceButtons ? 'B' : 'A', 0x1000),
                            key(s.swapFaceButtons ? 'A' : 'B', 0x2000),
                          ],
                        ),
                      ],
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                  children: [
                    _stick(
                      context,
                      state?.leftThumbX ?? 0,
                      state?.leftThumbY ?? 0,
                      (state?.buttonsMask ?? 0) & 0x40 != 0,
                    ),
                    _stick(
                      context,
                      state?.rightThumbX ?? 0,
                      state?.rightThumbY ?? 0,
                      (state?.buttonsMask ?? 0) & 0x80 != 0,
                    ),
                  ],
                ),
              ],
            ),
          ),
        SettingsGroup(
          children: [
            SwitchRow(
              title: '多手柄',
              value: s.multiController,
              onChanged: (v) =>
                  app.updateSettings(s.copyWith(multiController: v)),
            ),
            SwitchRow(
              title: '交换 AB / XY',
              value: s.swapFaceButtons,
              onChanged: (v) =>
                  app.updateSettings(s.copyWith(swapFaceButtons: v)),
            ),
            SwitchRow(
              title: '后台手柄',
              value: s.backgroundGamepad,
              onChanged: (v) =>
                  app.updateSettings(s.copyWith(backgroundGamepad: v)),
            ),
          ],
        ),
      ],
    );
  }
}
