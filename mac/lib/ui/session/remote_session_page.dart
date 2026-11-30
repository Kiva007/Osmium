import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:macos_ui/macos_ui.dart';

import '../../core/models/osmium_settings.dart';
import '../../services/session/remote_session_controller.dart';
import '../../state/app_controller.dart';
import '../theme/osmium_mac_theme.dart';
import '../widgets/osmium_card.dart';
import '../widgets/osmium_dialogs.dart';
import 'captcha_webview_page.dart';

class RemoteSessionPage extends ConsumerStatefulWidget {
  const RemoteSessionPage({super.key, required this.request});

  final SessionConnectRequest request;

  @override
  ConsumerState<RemoteSessionPage> createState() => _RemoteSessionPageState();
}

class _RemoteSessionPageState extends ConsumerState<RemoteSessionPage> {
  late final RemoteSessionController _session;
  final _focus = FocusNode();
  late final AppLifecycleListener _lifecycle;
  bool _fullScreen = false;
  bool _wasFullScreen = false;
  bool _showToolbar = false;
  bool _closing = false;
  bool _starting = false;
  int _buttons = 0;
  double _scrollX = 0;
  double _scrollY = 0;
  String? _shownToast;

  @override
  void initState() {
    super.initState();
    final app = ref.read(appControllerProvider);
    _session = RemoteSessionController(
      engine: ref.read(osmiumEngineProvider),
      platformBridge: ref.read(platformBridgeProvider),
      signaling: app.signaling,
      initialSettings: app.settings,
      refreshAuthToken: app.refreshLtokenForRemoteConnect,
      onDesktopWallpaperReceived: app.saveDeviceWallpaper,
      isSessionFocused: () =>
          mounted &&
          !_closing &&
          _focus.hasFocus &&
          WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed,
      solveCaptcha: (challenge) async {
        if (!mounted || _closing) return false;
        final result = await Navigator.of(context).push<Map<String, dynamic>>(
          CupertinoPageRoute(
            builder: (_) => CaptchaWebViewPage(
              challenge: challenge,
              accountService: app.accountService,
            ),
          ),
        );
        return result != null;
      },
    )..addListener(_onSessionChanged);
    _lifecycle = AppLifecycleListener(
      onInactive: _releaseInput,
      onHide: _releaseInput,
    );
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted || _closing) return;
      final bridge = _session.platformBridge;
      _wasFullScreen = await bridge.isFullScreen();
      if (!mounted || _closing) return;
      final fullScreen =
          _wasFullScreen ||
          app.settings.sessionWindowMode == SessionWindowMode.fullScreen;
      if (fullScreen) await _setFullScreen(true);
      if (!mounted || _closing) return;
      await bridge.setPreventSleep(app.settings.keepAwake);
      if (mounted && !_closing) await _connect();
    });
  }

  void _onSessionChanged() {
    final toast = _session.toastMessage;
    if (!mounted || _closing || toast == null || toast == _shownToast) return;
    _shownToast = toast;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !_closing) OsmiumToast.show(context, toast);
    });
  }

  Future<void> _connect() async {
    if (_starting) return;
    _starting = true;
    final app = ref.read(appControllerProvider);
    final request = widget.request;
    try {
      final token =
          await app.refreshLtokenForRemoteConnect() ??
          app.accountService.currentLtoken;
      if (!mounted || _closing) return;
      await _session.connect(request, ltoken: token);
      if (mounted && !_closing && _session.phase == SessionPhase.streaming) {
        await app.recordConnectionHistory(
          deviceId: request.targetDeviceId,
          deviceName: request.targetDeviceName,
          sameAccount: request.sameAccount,
        );
      }
    } finally {
      _starting = false;
    }
  }

  void _releaseInput() {
    _buttons = 0;
    _scrollX = _scrollY = 0;
    _session.releaseHeldInput();
  }

  Future<void> _setFullScreen(bool enabled) async {
    await _session.platformBridge.setFullScreen(enabled);
    if (mounted && !_closing) setState(() => _fullScreen = enabled);
  }

  Future<void> _close() async {
    if (_closing) return;
    _closing = true;
    _releaseInput();
    await _session.disconnect();
    await _session.platformBridge.setPreventSleep(false);
    await _session.platformBridge.setFullScreen(_wasFullScreen);
    if (mounted) Navigator.of(context).pop();
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    _focus.dispose();
    _session.removeListener(_onSessionChanged);
    if (!_closing) unawaited(_session.platformBridge.setPreventSleep(false));
    _session.dispose();
    super.dispose();
  }

  KeyEventResult _key(FocusNode node, KeyEvent event) {
    if (!_session.hasReceivedFirstFrame ||
        _session.phase != SessionPhase.streaming ||
        _session.viewOnly) {
      return KeyEventResult.ignored;
    }
    final usage = event.physicalKey.usbHidUsage;
    if (usage >> 16 != 7) return KeyEventResult.ignored;
    _session.sendHidKey(usage, event is! KeyUpEvent);
    return KeyEventResult.handled;
  }

  void _move(PointerEvent event, Size video) {
    if (_session.pointerCaptureActive || video.isEmpty) return;
    if (!_session.settings.absoluteMouse) {
      _session.sendRelativeMouse(event.delta.dx, event.delta.dy);
      return;
    }
    _session.sendAbsoluteMouse(
      event.localPosition.dx / video.width,
      event.localPosition.dy / video.height,
    );
  }

  void _updateButtons(int buttons) {
    final map = [
      kPrimaryMouseButton,
      kSecondaryMouseButton,
      kMiddleMouseButton,
      kBackMouseButton,
      kForwardMouseButton,
    ];
    for (var i = 0; i < map.length; ++i) {
      if (((_buttons ^ buttons) & map[i]) == 0) continue;
      final button = _session.settings.swapMouseButtons && i < 2
          ? 2 - i
          : i + 1;
      _session.sendMouseButton(button, buttons & map[i] != 0);
    }
    _buttons = buttons;
  }

  void _scroll(Offset delta) {
    final sign = _session.settings.reverseScroll ? -1 : 1;
    _scrollX += delta.dx * sign;
    _scrollY -= delta.dy * sign;
    final dx = _scrollX.truncate().clamp(-32768, 32767);
    final dy = _scrollY.truncate().clamp(-32768, 32767);
    if (dx == 0 && dy == 0) return;
    _scrollX -= dx;
    _scrollY -= dy;
    _session.sendMouseWheel(dx: dx, dy: dy);
  }

  Widget _video(BuildContext context) {
    if (!_session.hasReceivedFirstFrame || _session.textureId == null) {
      return const SizedBox.shrink();
    }
    final status = _session.hostStatus;
    final stats = _session.stats;
    final width = stats.videoWidth > 0 ? stats.videoWidth : status.streamWidth;
    final height = stats.videoHeight > 0
        ? stats.videoHeight
        : status.streamHeight;
    return Center(
      child: AspectRatio(
        aspectRatio: width > 0 && height > 0 ? width / height : 16 / 9,
        child: LayoutBuilder(
          builder: (_, constraints) {
            final size = constraints.biggest;
            return Focus(
              focusNode: _focus,
              autofocus: true,
              onKeyEvent: _key,
              onFocusChange: (focused) {
                if (!focused) _releaseInput();
              },
              child: Listener(
                behavior: HitTestBehavior.opaque,
                onPointerHover: (e) => _move(e, size),
                onPointerMove: (e) {
                  _move(e, size);
                  _updateButtons(e.buttons);
                },
                onPointerDown: (e) {
                  _focus.requestFocus();
                  _move(e, size);
                  _updateButtons(e.buttons);
                },
                onPointerUp: (e) => _updateButtons(e.buttons),
                onPointerCancel: (_) => _releaseInput(),
                onPointerSignal: (e) {
                  if (e is PointerScrollEvent) _scroll(e.scrollDelta);
                },
                child: RepaintBoundary(
                  child: Texture(textureId: _session.textureId!),
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  MacosPulldownMenuItem _item(String title, VoidCallback? action) =>
      MacosPulldownMenuItem(
        title: Text(title),
        enabled: action != null,
        onTap: action,
      );

  Widget _menu(String title, List<MacosPulldownMenuEntry> items) =>
      MacosPulldownButton(title: title, items: items.isEmpty ? null : items);

  void _settings(OsmiumSettings settings) {
    _session.applySettings(settings, updateVideo: true);
    unawaited(ref.read(appControllerProvider).updateSettings(settings));
  }

  Future<void> _sendFiles({bool directory = false}) async {
    try {
      final paths = directory
          ? [?await FilePicker.platform.getDirectoryPath()]
          : (await FilePicker.platform.pickFiles(allowMultiple: true))
                    ?.paths
                    .nonNulls
                    .toList() ??
                <String>[];
      if (!mounted || _closing || paths.isEmpty) return;
      await _session.sendFiles(paths);
    } on FileSystemException catch (error) {
      if (mounted) OsmiumToast.show(context, error.message);
    }
  }

  Widget _toolbar() {
    final streaming =
        _session.phase == SessionPhase.streaming &&
        _session.hasReceivedFirstFrame;
    final s = _session.settings;
    final app = ref.watch(appControllerProvider);
    final peer = app.findAccountDevice(widget.request.targetDeviceId);
    final macHost =
        _session.hostStatus.platform == 'macos' ||
        (peer?.osVersion.toLowerCase().startsWith('macos') ?? false);
    final canPower =
        widget.request.sameAccount &&
        peer?.allowRemotePower == true &&
        !_session.viewOnly;
    final stats = _session.stats;
    return ColoredBox(
      color: MacosTheme.of(context).canvasColor,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        child: Row(
          children: [
            Expanded(
              child: Text(
                widget.request.targetDeviceName,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            if (streaming) ...[
              Text(
                '${stats.routeLabel}  ${stats.rttMs} ms',
                style: const TextStyle(fontFeatures: OsmiumMacTheme.tabular),
              ),
              const SizedBox(width: 12),
              _menu('显示器', [
                for (final d in _session.hostStatus.displays)
                  _item(
                    '${d.isPrimary ? '• ' : ''}${d.name.isEmpty ? '显示器 ${d.index + 1}' : d.name}',
                    () => _session.switchDisplay(d.index),
                  ),
              ]),
              const SizedBox(width: 6),
              _menu('画质', [
                for (final (w, h) in [
                  (1280, 720),
                  (1920, 1080),
                  (2560, 1440),
                  (3840, 2160),
                ])
                  _item(
                    '${s.desiredHeight == h ? '✓ ' : ''}$w×$h',
                    () => _settings(
                      s.copyWith(desiredWidth: w, desiredHeight: h),
                    ),
                  ),
                const MacosPulldownMenuDivider(),
                for (final fps in [30, 60, 120, 240])
                  _item(
                    '${s.desiredFps == fps ? '✓ ' : ''}$fps FPS',
                    () => _settings(s.copyWith(desiredFps: fps)),
                  ),
                const MacosPulldownMenuDivider(),
                _item(
                  s.osdLevel == OsdLevel.off ? '显示性能统计' : '隐藏性能统计',
                  () => _settings(
                    s.copyWith(
                      osdLevel: s.osdLevel == OsdLevel.off
                          ? OsdLevel.compact
                          : OsdLevel.off,
                    ),
                  ),
                ),
              ]),
              const SizedBox(width: 6),
              _menu('输入', [
                _item(
                  _session.viewOnly ? '启用输入' : '仅查看',
                  _session.viewOnlyLocked
                      ? null
                      : () {
                          _releaseInput();
                          if (_session.pointerCaptureActive) {
                            unawaited(_session.togglePointerCapture());
                          }
                          _session.toggleViewOnly();
                        },
                ),
                _item(
                  _session.pointerCaptureActive ? '释放鼠标' : '锁定鼠标',
                  _session.viewOnly
                      ? null
                      : () {
                          _focus.requestFocus();
                          unawaited(_session.togglePointerCapture());
                        },
                ),
                _item(
                  '输入文本…',
                  _session.viewOnly
                      ? null
                      : () async {
                          final text = await showOsmiumTextInput(
                            context,
                            title: '输入文本',
                          );
                          if (text != null && mounted && !_closing) {
                            _session.sendUnicodeText(text);
                          }
                        },
                ),
                if (!macHost)
                  _item(
                    'Ctrl+Alt+Del',
                    _session.viewOnly
                        ? null
                        : () => _session.sendSystemAction(1),
                  ),
                _item(
                  macHost ? '活动监视器' : '任务管理器',
                  _session.viewOnly ? null : () => _session.sendSystemAction(2),
                ),
              ]),
              const SizedBox(width: 6),
              _menu('系统', [
                if (macHost)
                  _item(
                    '锁屏',
                    _session.viewOnly
                        ? null
                        : () => _session.sendSystemAction(3),
                  ),
                for (final (command, label) in [
                  ('restart', '重启'),
                  ('shutdown', '关机'),
                ])
                  _item(
                    label,
                    !canPower || peer == null
                        ? null
                        : () async {
                            if (!await showOsmiumConfirm(
                                  context,
                                  title:
                                      '$label「${widget.request.targetDeviceName}」？',
                                  confirmLabel: label,
                                  destructive: true,
                                ) ||
                                !mounted ||
                                _closing) {
                              return;
                            }
                            final response = await app.executeRemotePowerAction(
                              peer,
                              command,
                            );
                            if (mounted && !_closing) {
                              OsmiumToast.show(
                                context,
                                response.ok ? '已发送$label指令' : response.message,
                              );
                            }
                          },
                  ),
              ]),
              const SizedBox(width: 6),
              _menu('音频', [
                _item(_session.audioMuted ? '取消静音' : '静音', _session.toggleMute),
                if (!macHost)
                  _item(
                    _session.virtualSpeaker ? '关闭虚拟扬声器' : '启用虚拟扬声器',
                    _session.toggleVirtualSpeaker,
                  ),
                _item(
                  _session.micEnabled
                      ? '关闭麦克风'
                      : macHost
                      ? '在主机播放麦克风'
                      : '麦克风直通',
                  _session.canUseMic &&
                          (!macHost || _session.hostStatus.micPlayback)
                      ? _session.toggleMicPassthrough
                      : null,
                ),
              ]),
              const SizedBox(width: 6),
              _menu('传输', [
                _item(
                  '发送剪贴板',
                  s.sharedClipboardEnabled && !_session.viewOnly
                      ? _session.pushLocalClipboard
                      : null,
                ),
                _item('发送文件…', _session.canSendFiles ? _sendFiles : null),
                _item(
                  '发送文件夹…',
                  _session.canSendFiles
                      ? () => _sendFiles(directory: true)
                      : null,
                ),
                if (_session.lastReceivedFile case final path?)
                  _item(
                    '在访达中显示接收的文件',
                    () => _session.platformBridge.revealInFinder(path),
                  ),
              ]),
              const SizedBox(width: 8),
            ],
            MacosIconButton(
              icon: MacosIcon(
                _fullScreen
                    ? CupertinoIcons.fullscreen_exit
                    : CupertinoIcons.fullscreen,
              ),
              onPressed: () => _setFullScreen(!_fullScreen),
            ),
            const SizedBox(width: 8),
            OsmiumButton(
              controlSize: ControlSize.regular,
              secondary: true,
              onPressed: _close,
              child: const Text('断开'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _status() {
    final failed =
        _session.phase == SessionPhase.failed ||
        _session.phase == SessionPhase.ended;
    if (!failed && _session.hasReceivedFirstFrame) {
      return const SizedBox.shrink();
    }
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (!failed) const ProgressCircle(),
          const SizedBox(height: 16),
          Text(
            _session.statusText.isEmpty ? '正在连接…' : _session.statusText,
            style: const TextStyle(color: Color(0xFFFFFFFF)),
          ),
          if (failed) ...[
            const SizedBox(height: 16),
            OsmiumButton(
              controlSize: ControlSize.large,
              onPressed: _connect,
              child: const Text('重试'),
            ),
          ],
        ],
      ),
    );
  }

  Widget _hud() {
    final stats = _session.stats;
    final level = _session.settings.osdLevel;
    final transfer = _session.lastTransferProgress;
    final showStats = _session.hasReceivedFirstFrame && level != OsdLevel.off;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (_session.pointerCaptureActive) const Text('Esc 释放鼠标'),
        if (showStats)
          Text(
            [
              '${stats.fps} FPS  ·  ${stats.rttMs} ms',
              if (level.index >= OsdLevel.standard.index)
                '${stats.codecLabel}  ·  ${(stats.bitrateKbps / 1000).toStringAsFixed(1)} Mbps',
              if (level == OsdLevel.detailed)
                '丢包 ${stats.packetLossPercent.toStringAsFixed(1)}%  ·  解码 ${stats.decodeTimeMs.toStringAsFixed(1)} ms',
            ].join('  ·  '),
          ),
        if (transfer != null && !transfer.completed && !transfer.failed)
          Text(
            '${transfer.summaryName}  ${(transfer.progress * 100).round()}%',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: false,
    onPopInvokedWithResult: (didPop, _) {
      if (!didPop) unawaited(_close());
    },
    child: ColoredBox(
      color: const Color(0xFF000000),
      child: Column(
        children: [
          if (!_fullScreen)
            ListenableBuilder(
              listenable: _session,
              builder: (_, _) => _toolbar(),
            ),
          Expanded(
            child: Stack(
              fit: StackFit.expand,
              children: [
                ListenableBuilder(
                  listenable: _session,
                  builder: (context, _) => _video(context),
                ),
                ListenableBuilder(
                  listenable: _session,
                  builder: (_, _) => _status(),
                ),
                Positioned(
                  bottom: 12,
                  left: 12,
                  right: 12,
                  child: IgnorePointer(
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: const Color(0xA0000000),
                          borderRadius: BorderRadius.circular(7),
                        ),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 9,
                            vertical: 4,
                          ),
                          child: DefaultTextStyle(
                            style: const TextStyle(
                              color: Color(0xFFFFFFFF),
                              fontSize: 12,
                              fontFeatures: OsmiumMacTheme.tabular,
                            ),
                            child: ListenableBuilder(
                              listenable: _session,
                              builder: (_, _) => _hud(),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
                if (_fullScreen)
                  Positioned(
                    top: 0,
                    left: 0,
                    right: 0,
                    child: MouseRegion(
                      onEnter: (_) => setState(() => _showToolbar = true),
                      onExit: (_) => setState(() => _showToolbar = false),
                      child: _showToolbar
                          ? ListenableBuilder(
                              listenable: _session,
                              builder: (_, _) => _toolbar(),
                            )
                          : const SizedBox(height: 10),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    ),
  );
}
