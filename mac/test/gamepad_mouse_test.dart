import 'package:flutter_test/flutter_test.dart';
import 'package:osmium_mac/core/models/gamepad_mapping.dart';
import 'package:osmium_mac/services/engine/platform_bridge.dart';
import 'package:osmium_mac/services/session/gamepad_mouse.dart';

NativeGamepadEvent _pad(int buttons, {int x = 0, bool connected = true}) =>
    NativeGamepadEvent(
      controllerIndex: 0,
      connected: connected,
      buttonsMask: buttons,
      leftTrigger: 0,
      rightTrigger: 0,
      leftThumbX: x,
      leftThumbY: 0,
      rightThumbX: 0,
      rightThumbY: 0,
    );

void main() {
  test('mapping text preserves disabled and inverted inputs', () {
    expect(GamepadMapping.parseText('A:B, LY:-LY，RB:'), {
      'A': 'B',
      'LY': '-LY',
      'RB': '',
    });
    expect(() => GamepadMapping.parseText('A:b0'), throwsFormatException);
    expect(() => GamepadMapping.parseText('A:B,A:X'), throwsFormatException);
  });

  testWidgets('short Start press becomes a gamepad tap', (tester) async {
    final mouse = GamepadMouse(
      onActivate: (_) => fail('Short presses must not enter mouse mode'),
      move: (_, _) {},
      button: (_, _) {},
      scroll: (_, _) {},
    );
    expect(
      mouse.update(_pad(GamepadMouse.start), startWasDown: false),
      GamepadMouseInput.holdStart,
    );
    await tester.pump(const Duration(milliseconds: 100));
    expect(
      mouse.update(_pad(0), startWasDown: true),
      GamepadMouseInput.tapStart,
    );
    await tester.pump(GamepadMouse.holdDuration);
  });

  testWidgets('Start hold moves continuously and releases a held click', (
    tester,
  ) async {
    final activated = <int>[];
    final moves = <(double, double)>[];
    final buttons = <(int, bool)>[];
    final mouse = GamepadMouse(
      onActivate: activated.add,
      move: (dx, dy) => moves.add((dx, dy)),
      button: (button, down) => buttons.add((button, down)),
      scroll: (_, _) {},
    );
    final held = _pad(GamepadMouse.start | 0x1000, x: 32767);
    mouse.update(held, startWasDown: false);
    await tester.pump(GamepadMouse.holdDuration);
    expect(activated, [0]);
    expect(buttons, [(1, true)]);
    await tester.pump(const Duration(milliseconds: 40));
    expect(moves.length, greaterThan(1));
    mouse.update(_pad(0, connected: false), startWasDown: true);
    expect(buttons, [(1, true), (1, false)]);
    moves.clear();
    await tester.pump(const Duration(milliseconds: 40));
    expect(moves, isEmpty);
  });
}
