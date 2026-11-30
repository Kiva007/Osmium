class GamepadMapping {
  const GamepadMapping(this.bindings);

  final Map<String, String> bindings;

  static const buttons = <String, int>{
    '↑': 1,
    '↓': 2,
    '←': 4,
    '→': 8,
    '开始': 0x10,
    '返回': 0x20,
    'L3': 0x40,
    'R3': 0x80,
    'LB': 0x100,
    'RB': 0x200,
    '主页': 0x400,
    'A': 0x1000,
    'B': 0x2000,
    'X': 0x4000,
    'Y': 0x8000,
  };
  static const axes = ['LX', 'LY', 'RX', 'RY', 'LT', 'RT'];

  static bool _validInput(String input) =>
      input.isEmpty ||
      buttons.containsKey(input) ||
      axes.contains(input) ||
      (input.startsWith('-') && axes.contains(input.substring(1)));

  static Map<String, String> parseText(String text) {
    final bindings = <String, String>{};
    if (text.trim().isEmpty) return const {};
    for (final binding in text.split(RegExp(r'[,，\n]'))) {
      final pair = binding.split(':');
      if (pair.length != 2) {
        throw const FormatException('Expected output:input');
      }
      final output = pair[0].trim();
      final input = pair[1].trim();
      if ((!buttons.containsKey(output) && !axes.contains(output)) ||
          !_validInput(input) ||
          bindings.containsKey(output)) {
        throw const FormatException('Invalid gamepad binding');
      }
      bindings[output] = input;
    }
    return decode(bindings);
  }

  static Map<String, String> decode(Object? json) {
    if (json is! Map) return const {};
    final result = <String, String>{};
    for (final output in [...buttons.keys, ...axes]) {
      final input = json[output];
      if (input is! String || input == output) continue;
      if (_validInput(input)) {
        result[output] = input;
      }
    }
    return Map.unmodifiable(result);
  }

  (int, int, int, int, int, int, int) apply({
    required int mask,
    required int lx,
    required int ly,
    required int rx,
    required int ry,
    required int lt,
    required int rt,
  }) {
    if (bindings.isEmpty) return (mask, lx, ly, rx, ry, lt, rt);
    final axes = {
      'LX': lx,
      'LY': ly,
      'RX': rx,
      'RY': ry,
      'LT': (lt * 32767 / 255).round(),
      'RT': (rt * 32767 / 255).round(),
    };
    int read(String output) {
      final input = bindings[output] ?? output;
      final button = buttons[input];
      if (button != null) return mask & button != 0 ? 32767 : 0;
      if (input.startsWith('-')) return -(axes[input.substring(1)] ?? 0);
      return axes[input] ?? 0;
    }

    var outputButtons = 0;
    for (final entry in buttons.entries) {
      if (read(entry.key) > 16383) outputButtons |= entry.value;
    }
    int trigger(String axis) =>
        (read(axis).clamp(0, 32767) * 255 / 32767).round();
    return (
      outputButtons,
      read('LX').clamp(-32767, 32767),
      read('LY').clamp(-32767, 32767),
      read('RX').clamp(-32767, 32767),
      read('RY').clamp(-32767, 32767),
      trigger('LT'),
      trigger('RT'),
    );
  }
}
