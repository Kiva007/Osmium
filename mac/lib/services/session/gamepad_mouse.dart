import 'dart:async';

import '../engine/platform_bridge.dart';

enum GamepadMouseInput { gamepad, holdStart, tapStart, mouse }

class GamepadMouse {
  GamepadMouse({
    required this.onActivate,
    required this.move,
    required this.button,
    required this.scroll,
  });

  static const start = 0x10;
  static const _mouseButtons = [0x1000, 0x2000];
  static const holdDuration = Duration(milliseconds: 500);
  static const _tick = Duration(milliseconds: 16);

  final void Function(int index) onActivate;
  final void Function(double dx, double dy) move;
  final void Function(int button, bool down) button;
  final void Function(int dx, int dy) scroll;

  NativeGamepadEvent? _held;
  Timer? _timer;
  bool _active = false;
  int _buttons = 0;
  double _wheelX = 0;
  double _wheelY = 0;

  int? get controllerIndex => _held?.controllerIndex;

  GamepadMouseInput update(
    NativeGamepadEvent event, {
    required bool startWasDown,
  }) {
    final down = event.connected && event.buttonsMask & start != 0;
    if (controllerIndex == event.controllerIndex) {
      if (!down) {
        final tapped = event.connected && !_active;
        reset();
        return tapped ? GamepadMouseInput.tapStart : GamepadMouseInput.gamepad;
      }
      _held = event;
      if (_active) _updateButtons(event.buttonsMask);
      return _active ? GamepadMouseInput.mouse : GamepadMouseInput.holdStart;
    }
    if (_held != null || !down || startWasDown) {
      return GamepadMouseInput.gamepad;
    }

    _held = event;
    _timer = Timer(holdDuration, () {
      _active = true;
      onActivate(event.controllerIndex);
      _updateButtons(_held!.buttonsMask);
      _timer = Timer.periodic(_tick, (_) => _movePointer());
    });
    return GamepadMouseInput.holdStart;
  }

  void _updateButtons(int mask) {
    for (var i = 0; i < _mouseButtons.length; i++) {
      final bit = _mouseButtons[i];
      if ((_buttons ^ mask) & bit != 0) button(i + 1, mask & bit != 0);
    }
    _buttons = mask;
  }

  void _movePointer() {
    final state = _held!;
    final dx = _axis(state.leftThumbX) * 16;
    final dy = -_axis(state.leftThumbY) * 16;
    if (dx != 0 || dy != 0) move(dx, dy);
    _wheelX += _axis(state.rightThumbX) * 0.25;
    _wheelY += _axis(state.rightThumbY) * 0.25;
    final x = _wheelX.truncate();
    final y = _wheelY.truncate();
    if (x != 0 || y != 0) scroll(x, y);
    _wheelX -= x;
    _wheelY -= y;
  }

  double _axis(int value) {
    const deadZone = 6000;
    final magnitude = (value.abs() - deadZone).clamp(0, 32767 - deadZone);
    return value.sign * magnitude / (32767 - deadZone);
  }

  void reset() {
    _timer?.cancel();
    _timer = null;
    _held = null;
    _active = false;
    _updateButtons(0);
    _wheelX = _wheelY = 0;
  }
}
