import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:macos_glass/macos_glass.dart' show GlassMenuItem, showGlassMenu;
import 'package:macos_ui/macos_ui.dart';

import '../../core/models/host_status.dart';
import '../../core/models/osmium_settings.dart';
import '../../core/models/remote_session_profile.dart';
import '../../services/session/remote_session_controller.dart';
import '../../state/app_controller.dart';
import '../theme/osmium_mac_theme.dart';
import '../widgets/osmium_card.dart';
import '../widgets/osmium_dialogs.dart';
import 'captcha_webview_page.dart';

class RemoteSessionPage extends ConsumerStatefulWidget {
  const RemoteSessionPage({super.key, required this.request, this.controller});

  final SessionConnectRequest request;

  /// Test seam (screenshot harness): used instead of a new controller.
  final RemoteSessionController? controller;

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
    final deviceId = widget.request.targetDeviceId;
    final profile = app.sessionProfileFor(deviceId);
    _session =
        (widget.controller ??
              RemoteSessionController(
                engine: ref.read(osmiumEngineProvider),
                platformBridge: ref.read(platformBridgeProvider),
                signaling: app.signaling,
                initialSettings: profile.apply(app.settings),
                profile: profile,
                onProfileChanged: (p) => app.saveSessionProfile(deviceId, p),
                refreshAuthToken: app.refreshLtokenForRemoteConnect,
                onDesktopWallpaperReceived: app.saveDeviceWallpaper,
                isSessionFocused: () =>
                    mounted &&
                    !_closing &&
                    _focus.hasFocus &&
                    WidgetsBinding.instance.lifecycleState ==
                        AppLifecycleState.resumed,
                solveCaptcha: (challenge) async {
                  if (!mounted || _closing) return false;
                  final result = await Navigator.of(context)
                      .push<Map<String, dynamic>>(
                        CupertinoPageRoute(
                          builder: (_) => CaptchaWebViewPage(
                            challenge: challenge,
                            accountService: app.accountService,
                          ),
                        ),
                      );
                  return result != null;
                },
              ))
          ..addListener(_onSessionChanged);
    _lifecycle = AppLifecycleListener(
      onInactive: _loseFocus,
      onHide: _loseFocus,
      onResume: () => _session.setWindowFocused(true),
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

  void _loseFocus() {
    _releaseInput();
    _session.setWindowFocused(false);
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

  GlassMenuItem<VoidCallback?> _item(String title, VoidCallback? action) =>
      GlassMenuItem(value: action, label: title, enabled: action != null);

  void _settings(OsmiumSettings settings) {
    final changed = RemoteSessionProfile.diff(_session.settings, settings);
    _session.applySettings(settings, updateVideo: true);
    if (changed.isEmpty) return;
    final app = ref.read(appControllerProvider);
    _session.profile.settings.addAll(changed);
    unawaited(
      app.saveSessionProfile(widget.request.targetDeviceId, _session.profile),
    );
    unawaited(app.updateSettingsFromSession(changed));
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

  /// Windows session title bar: brand chip with the host name, browser-style
  /// display tabs, the screen-locked pill and the single 控制中心 menu.
  Widget _toolbar() {
    final streaming =
        _session.phase == SessionPhase.streaming &&
        _session.hasReceivedFirstFrame;
    final s = _session.settings;
    final app = ref.watch(appControllerProvider);
    final peer = app.findAccountDevice(widget.request.targetDeviceId);
    final status = _session.hostStatus;
    final macHost =
        status.platform == 'macos' ||
        (peer?.osVersion.toLowerCase().startsWith('macos') ?? false);
    final canPower =
        widget.request.sameAccount &&
        peer?.allowRemotePower == true &&
        !_session.viewOnly;
    final displays = streaming ? status.displays : const <HostDisplayDto>[];
    String displayName(HostDisplayDto d) {
      final base = d.deviceName.trim().isNotEmpty
          ? d.deviceName.trim()
          : d.name.trim().isNotEmpty
          ? d.name.trim()
          : 'DISPLAY${d.index + 1}';
      return displays.length > 1 ? '${d.index + 1}. $base' : base;
    }

    Future<void> power(String command, String label) async {
      if (peer == null ||
          !await showOsmiumConfirm(
            context,
            title: '$label「${widget.request.targetDeviceName}」？',
            confirmLabel: label,
            destructive: true,
          ) ||
          !mounted ||
          _closing) {
        return;
      }
      final response = await app.executeRemotePowerAction(peer, command);
      if (mounted && !_closing) {
        OsmiumToast.show(
          context,
          response.ok ? '已发送$label指令' : response.message,
        );
      }
    }

    final menu = <GlassMenuItem<VoidCallback?>>[
      if (streaming) ...[
        _item('显示器', null),
        for (final d in displays)
          _item(
            '${status.activeDisplayIndex == d.index ? '✓ ' : ''}'
            '${displayName(d)}${d.isPrimary ? ' (主)' : ''}',
            () => _session.switchDisplay(d.index),
          ),
        _item('画质', null),
        for (final (w, h) in [
          (1280, 720),
          (1920, 1080),
          (2560, 1440),
          (3840, 2160),
        ])
          _item(
            '${s.desiredHeight == h ? '✓ ' : ''}$w×$h',
            () => _settings(s.copyWith(desiredWidth: w, desiredHeight: h)),
          ),
        for (final fps in [30, 60, 120, 240])
          _item(
            '${s.desiredFps == fps ? '✓ ' : ''}$fps FPS',
            () => _settings(s.copyWith(desiredFps: fps)),
          ),
        _item('鼠标与操控', null),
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
        _item('声音', null),
        _item(_session.audioMuted ? '取消静音' : '静音', _session.toggleMute),
        if (!macHost ||
            status.speakerMuteSupported ||
            status.virtualSpeakerActive)
          _item(
            _session.virtualSpeaker ? '恢复被控端扬声器' : '静音被控端扬声器',
            _session.canToggleVirtualSpeaker
                ? _session.toggleVirtualSpeaker
                : null,
          ),
        _item(
          _session.micEnabled
              ? '关闭麦克风'
              : macHost
              ? '在主机播放麦克风'
              : '麦克风直通',
          _session.canUseMic && (!macHost || status.micPlayback)
              ? _session.toggleMicPassthrough
              : null,
        ),
        _item('剪贴板与传输', null),
        _item(
          '发送剪贴板',
          s.sharedClipboardEnabled && !_session.viewOnly
              ? _session.pushLocalClipboard
              : null,
        ),
        _item('发送文件…', _session.canSendFiles ? _sendFiles : null),
        _item(
          '发送文件夹…',
          _session.canSendFiles ? () => _sendFiles(directory: true) : null,
        ),
        if (_session.lastReceivedFile case final path?)
          _item(
            '在访达中显示接收的文件',
            () => _session.platformBridge.revealInFinder(path),
          ),
        _item('工具', null),
        if (status.allowPrivacyScreen)
          _item(
            status.privacyScreenActive ? '关闭隐私屏' : '开启隐私屏',
            _session.canTogglePrivacyScreen
                ? _session.togglePrivacyScreen
                : null,
          ),
        if (!macHost)
          _item(
            'Ctrl+Alt+Del',
            _session.viewOnly ? null : () => _session.sendSystemAction(1),
          ),
        _item(
          macHost ? '活动监视器' : '任务管理器',
          _session.viewOnly ? null : () => _session.sendSystemAction(2),
        ),
        if (macHost)
          _item(
            '锁屏',
            _session.viewOnly ? null : () => _session.sendSystemAction(3),
          ),
        _item('远程重启', canPower ? () => power('restart', '重启') : null),
        _item('远程关机', canPower ? () => power('shutdown', '关机') : null),
        _item('更多', null),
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
      ],
      _item(_fullScreen ? '退出全屏' : '全屏视图', () => _setFullScreen(!_fullScreen)),
      _item('断开远程连接', _close),
    ];

    final divider = OsmiumMacTheme.divider(context);
    return Container(
      // Windowed: unified-toolbar height with room for the traffic lights.
      height: _fullScreen ? 46 : 52,
      padding: EdgeInsets.only(left: _fullScreen ? 12 : 84, right: 12),
      decoration: BoxDecoration(
        color: MacosTheme.of(context).canvasColor,
        border: Border(bottom: BorderSide(color: divider)),
      ),
      child: Row(
        children: [
          const Image(
            image: AssetImage('assets/images/osmium_logo.png'),
            width: 17,
            height: 17,
          ),
          const SizedBox(width: 8),
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 220),
            child: Text(
              widget.request.targetDeviceName,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  for (final d in displays) ...[
                    _DisplayTab(
                      label: displayName(d),
                      tooltip:
                          '${displayName(d)}${d.isPrimary ? ' (主)' : ''} - '
                          '${d.width}×${d.height} @ ${d.refreshRate}Hz',
                      selected: status.activeDisplayIndex == d.index,
                      onTap: () => _session.switchDisplay(d.index),
                    ),
                    Container(width: 1, height: 14, color: divider),
                  ],
                ],
              ),
            ),
          ),
          if (streaming && status.privacyScreenActive)
            const Padding(
              padding: EdgeInsets.only(right: 8),
              child: Text('隐私屏'),
            ),
          if (streaming && status.screenLocked) ...[
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
              decoration: BoxDecoration(
                color: OsmiumMacTheme.danger.withValues(alpha: 0.14),
                borderRadius: BorderRadius.circular(6),
              ),
              child: const Text(
                '当前已锁屏',
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w600,
                  color: OsmiumMacTheme.danger,
                ),
              ),
            ),
            const SizedBox(width: 8),
          ],
          Builder(
            builder: (buttonContext) => OsmiumButton(
              secondary: true,
              onPressed: () async {
                final box = buttonContext.findRenderObject()! as RenderBox;
                final picked = await showGlassMenu(
                  buttonContext,
                  anchor: box.localToGlobal(Offset.zero) & box.size,
                  items: menu,
                  minWidth: 232,
                );
                if (mounted && !_closing) picked?.value?.call();
              },
              child: const Row(
                mainAxisSize: MainAxisSize.min,
                spacing: 6,
                children: [
                  Icon(CupertinoIcons.slider_horizontal_3, size: 14),
                  Text('控制中心'),
                ],
              ),
            ),
          ),
        ],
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

/// Windows browser-style display tab: selected tab gets a filled top-rounded
/// background that merges into the video below.
class _DisplayTab extends StatefulWidget {
  const _DisplayTab({
    required this.label,
    required this.tooltip,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final String tooltip;
  final bool selected;
  final VoidCallback onTap;

  @override
  State<_DisplayTab> createState() => _DisplayTabState();
}

class _DisplayTabState extends State<_DisplayTab> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final fill = widget.selected
        ? OsmiumMacTheme.cardStroke(context)
        : _hover
        ? OsmiumMacTheme.divider(context)
        : const Color(0x00000000);
    return MacosTooltip(
      message: widget.tooltip,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(
          onTap: widget.onTap,
          child: Container(
            height: 32,
            margin: const EdgeInsets.symmetric(horizontal: 2),
            padding: const EdgeInsets.symmetric(horizontal: 16),
            decoration: BoxDecoration(
              color: fill,
              borderRadius: BorderRadius.circular(7),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              spacing: 6,
              children: [
                const MacosIcon(CupertinoIcons.desktopcomputer, size: 13),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 150),
                  child: Text(
                    widget.label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: widget.selected
                          ? FontWeight.w600
                          : FontWeight.w400,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
