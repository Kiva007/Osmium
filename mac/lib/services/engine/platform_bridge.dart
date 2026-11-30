import 'dart:async';

import 'package:flutter/services.dart';

class NativeSurfaceInfo {
  const NativeSurfaceInfo({
    required this.textureId,
    required this.surfaceHandleId,
  });

  final int textureId;
  final int surfaceHandleId;
}

sealed class NativeInputEvent {
  const NativeInputEvent();
}

class NativeSurfaceChangedEvent extends NativeInputEvent {
  const NativeSurfaceChangedEvent(this.surfaceHandleId);
  final int surfaceHandleId;
}

class NativePointerDeltaEvent extends NativeInputEvent {
  const NativePointerDeltaEvent(this.dx, this.dy);
  final double dx;
  final double dy;
}

class NativePointerButtonEvent extends NativeInputEvent {
  const NativePointerButtonEvent(this.button, this.isDown);
  final int button;
  final bool isDown;
}

class NativePointerWheelEvent extends NativeInputEvent {
  const NativePointerWheelEvent(this.dx, this.dy);
  final int dx;
  final int dy;
}

/// Pointer capture ended on the native side (Esc chord, window lost focus).
class NativePointerCaptureLostEvent extends NativeInputEvent {
  const NativePointerCaptureLostEvent();
}

/// A key swallowed by the system-shortcut event tap (Cmd+Tab, Cmd+Space, ...).
/// [usage] is the USB HID usage on page 0x07, the same space as
/// `PhysicalKeyboardKey.usbHidUsage & 0xFFFF`.
class NativeSystemKeyEvent extends NativeInputEvent {
  const NativeSystemKeyEvent(this.usage, this.isDown);
  final int usage;
  final bool isDown;
}

class NativeGamepadEvent extends NativeInputEvent {
  const NativeGamepadEvent({
    required this.controllerIndex,
    required this.connected,
    required this.buttonsMask,
    required this.leftTrigger,
    required this.rightTrigger,
    required this.leftThumbX,
    required this.leftThumbY,
    required this.rightThumbX,
    required this.rightThumbY,
    this.profile = '',
  });

  final int controllerIndex;
  final String profile;
  final bool connected;
  final int buttonsMask;
  final int leftTrigger;
  final int rightTrigger;
  final int leftThumbX;
  final int leftThumbY;
  final int rightThumbX;
  final int rightThumbY;
}

class GamepadInfo {
  const GamepadInfo({
    required this.index,
    required this.name,
    required this.vendor,
    this.profile = '',
  });

  final int index;
  final String name;
  final String vendor;
  final String profile;
}

/// Native side lives in `macos/Runner/OsmiumNativePlugin.swift`.
class PlatformBridge {
  static const _methodChannel = MethodChannel('com.osmium.mac/native');
  static const _eventChannel = EventChannel('com.osmium.mac/input_events');
  static const _deepLinkChannel = EventChannel('com.osmium.mac/deep_links');

  Stream<NativeInputEvent>? _events;
  Stream<String>? _deepLinks;

  Stream<String> get deepLinks {
    _deepLinks ??= _deepLinkChannel
        .receiveBroadcastStream()
        .where((e) => e is String && e.isNotEmpty)
        .cast<String>();
    return _deepLinks!;
  }

  Future<T?> _invoke<T>(String method, [Map<String, Object?>? args]) async {
    try {
      return await _methodChannel.invokeMethod<T>(method, args);
    } catch (_) {
      return null;
    }
  }

  Future<String?> getInitialDeepLink() async {
    final res = await _invoke<String>('getInitialDeepLink');
    return (res == null || res.isEmpty) ? null : res;
  }

  Future<bool> openExternalUrl(String url) async {
    if (url.trim().isEmpty) return false;
    return await _invoke<bool>('openExternalUrl', {'url': url.trim()}) ?? false;
  }

  Future<void> revealInFinder(String path) =>
      _invoke<void>('revealInFinder', {'path': path});

  Future<String?> getComputerName() => _invoke<String>('getComputerName');

  Future<void> showMainWindow() => _invoke<void>('showMainWindow');

  Future<void> hostSessionStarted({
    required String controllerName,
    required bool notify,
    required bool dockAttention,
    required bool lockWindow,
  }) => _invoke<void>('hostSessionStarted', {
    'controllerName': controllerName,
    'notify': notify,
    'dockAttention': dockAttention,
    'lockWindow': lockWindow,
  });

  Future<void> hostSessionEnded() => _invoke<void>('hostSessionEnded');

  /// Returns null when the picker is canceled and false if import fails.
  Future<bool?> choosePrivacyWallpaper() =>
      _invoke<bool>('choosePrivacyWallpaper');

  Future<String?> privacyWallpaperPath() =>
      _invoke<String>('privacyWallpaperPath');

  Future<String?> desktopWallpaperPath() =>
      _invoke<String>('desktopWallpaperPath');

  Future<List<String>> hostDisplays() async =>
      (await _invoke<List<Object?>>('hostDisplays'))
          ?.whereType<String>()
          .toList() ??
      const [];

  Future<Map<Object?, Object?>> hostPermissionStatus() async =>
      await _invoke<Map<Object?, Object?>>('hostPermissionStatus') ?? const {};

  Future<bool> openHostPermissionSettings(String permission) async =>
      await _invoke<bool>('openHostPermissionSettings', {
        'permission': permission,
      }) ??
      false;

  Future<String?> hostPermissions({bool request = false}) =>
      _invoke<String>('hostPermissions', {'request': request});

  Future<String?> systemProxyForUrl(String url) =>
      _invoke<String>('systemProxyForUrl', {'url': url});

  Future<void> setHostGamepadReports(List<Uint8List> reports) =>
      _invoke<void>('hostGamepadReports', {'reports': reports});

  Future<bool> supportsHostAudio() async =>
      await _invoke<bool>('supportsHostAudio') ?? false;

  Future<Map<Object?, Object?>?> readSessionClipboard({
    int? previousRevision,
    bool manual = false,
    bool includeTextAndImage = true,
    bool includeFiles = false,
  }) => _invoke<Map<Object?, Object?>>('readSessionClipboard', {
    'previousRevision': previousRevision,
    'manual': manual,
    'includeTextAndImage': includeTextAndImage,
    'includeFiles': includeFiles,
  });

  Future<bool> writeSessionClipboard(Object value) async =>
      await _invoke<bool>('writeSessionClipboard', {'value': value}) ?? false;

  Future<int?> launchApplication(String path) =>
      _invoke<int>('launchApplication', {'path': path});

  Future<Map<Object?, Object?>?> desktopOptions() =>
      _invoke<Map<Object?, Object?>>('desktopOptions');

  Future<bool> setMenuBarEnabled(bool enabled) async =>
      await _invoke<bool>('setMenuBarEnabled', {'enabled': enabled}) ?? false;

  Future<bool> setLaunchAtLogin(bool enabled) async =>
      await _invoke<bool>('setLaunchAtLogin', {'enabled': enabled}) ?? false;

  Future<void> openLoginItemsSettings() =>
      _invoke<void>('openLoginItemsSettings');

  Future<Map<Object?, Object?>?> ethernetWakeAddresses() =>
      _invoke<Map<Object?, Object?>>('ethernetWakeAddresses');

  Future<bool> requestPowerAuthorization() async =>
      await _invoke<bool>('requestPowerAuthorization') ?? false;

  Future<void> performPowerAction(String action) =>
      _invoke<void>('performPowerAction', {'action': action});

  Future<String?> getAppVersion() => _invoke<String>('getAppVersion');

  Stream<NativeInputEvent> get events {
    _events ??= _eventChannel
        .receiveBroadcastStream()
        .map(_parseEvent)
        .where((e) => e != null)
        .cast<NativeInputEvent>();
    return _events!;
  }

  NativeInputEvent? _parseEvent(dynamic raw) {
    if (raw is! Map) return null;
    final kind = raw['kind']?.toString() ?? '';
    int i(String k, [int d = 0]) => (raw[k] as num?)?.toInt() ?? d;
    switch (kind) {
      case 'surface_changed':
        return NativeSurfaceChangedEvent(i('surfaceHandleId'));
      case 'pointer_delta':
        return NativePointerDeltaEvent(
          (raw['dx'] as num?)?.toDouble() ?? 0.0,
          (raw['dy'] as num?)?.toDouble() ?? 0.0,
        );
      case 'pointer_button':
        return NativePointerButtonEvent(i('button', 1), raw['isDown'] == true);
      case 'pointer_wheel':
        return NativePointerWheelEvent(i('dx'), i('dy'));
      case 'pointer_capture_lost':
        return const NativePointerCaptureLostEvent();
      case 'system_key':
        return NativeSystemKeyEvent(i('usage'), raw['isDown'] == true);
      case 'gamepad':
        return NativeGamepadEvent(
          controllerIndex: i('controllerIndex'),
          profile: raw['profile']?.toString() ?? '',
          connected: i('connected') != 0,
          buttonsMask: i('buttonsMask'),
          leftTrigger: i('leftTrigger'),
          rightTrigger: i('rightTrigger'),
          leftThumbX: i('leftThumbX'),
          leftThumbY: i('leftThumbY'),
          rightThumbX: i('rightThumbX'),
          rightThumbY: i('rightThumbY'),
        );
      default:
        return null;
    }
  }

  Future<NativeSurfaceInfo?> createSurface({
    int width = 1920,
    int height = 1080,
  }) async {
    final res = await _invoke<Map<Object?, Object?>>('createSurface', {
      'width': width,
      'height': height,
    });
    if (res == null) return null;
    return NativeSurfaceInfo(
      textureId: (res['textureId'] as num?)?.toInt() ?? -1,
      surfaceHandleId: (res['surfaceHandleId'] as num?)?.toInt() ?? 0,
    );
  }

  /// The video texture follows the decoded frame size, so nothing to resize.
  Future<void> resizeSurface({required int width, required int height}) async {}

  Future<int> rebindSurface() async => await _invoke<int>('rebindSurface') ?? 0;

  Future<void> destroySurface() => _invoke<void>('destroySurface');

  /// Hides and locks the cursor; deltas arrive as [NativePointerDeltaEvent].
  Future<bool> setPointerCapture(bool enabled) async =>
      await _invoke<bool>('setPointerCapture', {'enabled': enabled}) ?? false;

  /// Swallows system shortcuts (Cmd+Tab, Cmd+Space, Mission Control keys)
  /// while the session window is key. Needs the Accessibility permission;
  /// returns false when it is not granted.
  Future<bool> setSystemKeyCapture(bool enabled) async =>
      await _invoke<bool>('setSystemKeyCapture', {'enabled': enabled}) ?? false;

  Future<bool> isAccessibilityTrusted({bool prompt = false}) async =>
      await _invoke<bool>('isAccessibilityTrusted', {'prompt': prompt}) ??
      false;

  Future<bool> requestMicrophonePermission() async =>
      await _invoke<bool>('requestMicrophonePermission') ?? false;

  Future<bool> isFullScreen() async =>
      await _invoke<bool>('isFullScreen') ?? false;

  Future<void> setFullScreen(bool enabled) =>
      _invoke<void>('setFullScreen', {'enabled': enabled});

  /// Keeps the display awake and blocks idle sleep while streaming.
  Future<void> setPreventSleep(bool enabled) =>
      _invoke<void>('setPreventSleep', {'enabled': enabled});

  Future<List<GamepadInfo>> listGamepads() async {
    final res = await _invoke<List<Object?>>('listGamepads');
    if (res == null) return const [];
    return res.whereType<Map<Object?, Object?>>().map((m) {
      return GamepadInfo(
        index: (m['index'] as num?)?.toInt() ?? 0,
        name: m['name']?.toString() ?? '',
        vendor: m['vendor']?.toString() ?? '',
        profile: m['profile']?.toString() ?? '',
      );
    }).toList();
  }

  /// Gamepad state is sent on [events] whenever someone listens.
  /// [swapFaceButtons] swaps A/B and X/Y (Nintendo layout).
  /// [background] keeps reading controllers while the app is inactive.
  Future<void> configureGamepad({
    required bool swapFaceButtons,
    required bool background,
  }) => _invoke<void>('configureGamepad', {
    'swapFaceButtons': swapFaceButtons,
    'background': background,
  });

  /// Center-crops and compresses raw image bytes into a 128x128 JPEG data URI
  /// within the server's avatar size limit (<= 48 KiB target, <= 64 KiB max).
  Future<String?> compressAvatar(Uint8List bytes) async {
    if (bytes.isEmpty) return null;
    final res = await _invoke<String>('compressAvatar', {'bytes': bytes});
    return (res == null || res.isEmpty) ? null : res;
  }
}
