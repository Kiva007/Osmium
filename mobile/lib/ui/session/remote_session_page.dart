import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/models/account_models.dart';
import '../../core/models/osmium_settings.dart';
import '../../core/models/remote_session_profile.dart';
import '../../services/session/remote_session_controller.dart';
import '../../services/signaling/lan_signaling_client.dart';
import '../../state/app_controller.dart';
import '../auth/captcha_webview_page.dart';
import 'widgets/session_signals.dart';
import 'widgets/session_view.dart';
import 'widgets/virtual_keyboard_overlay.dart';

class RemoteSessionPage extends ConsumerStatefulWidget {
  const RemoteSessionPage({super.key, required this.request, this.lanSignaling});

  final SessionConnectRequest request;

  /// 局域网会话专用的信令客户端（由 home_shell 按请求创建）.
  /// 为空时用云端信令；非空时本次会话全程走局域网直连.
  final LanSignalingClient? lanSignaling;

  @override
  ConsumerState<RemoteSessionPage> createState() => _RemoteSessionPageState();
}

class _RemoteSessionPageState extends ConsumerState<RemoteSessionPage> {
  late final RemoteSessionController _session;
  late final SessionSignals _signals;
  bool _panelOpen = false;
  KeyboardOverlayMode _keyboardMode = KeyboardOverlayMode.none;

  @override
  void initState() {
    super.initState();
    final app = ref.read(appControllerProvider);
    final deviceId = widget.request.targetDeviceId;
    // 局域网手动输入 IP 时没有设备码：不用历史里的 per-host 配置，
    // 会话配置也不落盘（避免把 IP 拼成的 key 写进配置）.
    final hasDeviceId = deviceId.isNotEmpty;
    final profile = hasDeviceId
        ? app.sessionProfileFor(deviceId)
        : RemoteSessionProfile();
    _session = RemoteSessionController(
      engine: ref.read(osmiumEngineProvider),
      platformBridge: ref.read(platformBridgeProvider),
      signaling: widget.lanSignaling ?? ref.read(signalingClientProvider),
      initialSettings: profile.apply(app.settings),
      profile: profile,
      onProfileChanged: hasDeviceId
          ? (p) => app.saveSessionProfile(deviceId, p)
          : null,
      solveCaptcha: widget.request.isLan ? null : _solveCaptcha,
      refreshAuthToken: widget.request.isLan
          ? null
          : app.refreshLtokenForRemoteConnect,
      onDesktopWallpaperReceived: (deviceId, bytes) {
        app.saveDeviceWallpaper(deviceId, bytes);
      },
    );
    _signals = SessionSignals(_session);

    scheduleMicrotask(_startConnect);
  }

  Future<void> _startConnect() async {
    final app = ref.read(appControllerProvider);
    if (widget.request.isLan) {
      // 局域网模式：不要求登录、不取 ltoken；TCP 由控制器握手前现拨.
      // 局域网会话不进连接历史：历史行点开永远走云端连接，记进去
      // 会把局域网会话误路由成云端连接.
      if (!mounted) return;
      await _session.connectLan(widget.request);
      return;
    }
    app.recordConnectionHistory(
      deviceId: widget.request.targetDeviceId,
      deviceName: widget.request.targetDeviceName,
      savedAccessCode: widget.request.sameAccount
          ? ''
          : widget.request.accessCode,
      sameAccount: widget.request.sameAccount,
    );
    String ltoken = app.accountService.currentLtoken;
    final sess = app.accountService.session;
    if (app.accountService.isLoggedIn &&
        (ltoken.isEmpty ||
            sess == null ||
            sess.isLtokenExpiringSoon ||
            !app.signaling.isAccountAuthenticated)) {
      ltoken = (await app.refreshLtokenForRemoteConnect()) ??
          app.accountService.currentLtoken;
    } else {
      await app.accountService.ensureAuthenticated();
      ltoken = app.accountService.currentLtoken;
    }
    if (!mounted) return;
    await _session.connect(
      widget.request,
      ltoken: ltoken,
    );
  }

  Future<bool> _solveCaptcha(AccountChallengeInfo challenge) async {
    if (!mounted) return false;
    final result = await Navigator.of(context).push<Map<String, dynamic>>(
      MaterialPageRoute(
        builder: (_) => CaptchaWebViewPage(
          challenge: challenge,
          accountService: ref.read(accountServiceProvider),
        ),
      ),
    );
    return result != null;
  }

  @override
  void dispose() {
    _signals.dispose();
    _session.dispose();
    // 控制器 dispose 时已同步发出 session_end（TCP 缓冲内），
    // 再关 socket；顺序不能反.
    widget.lanSignaling?.dispose();
    super.dispose();
  }

  Future<void> _exitSession() async {
    await _session.disconnect();
    if (mounted) Navigator.of(context).pop();
  }

  void _updateSettings(OsmiumSettings next) {
    final changed = RemoteSessionProfile.diff(_session.settings, next);
    _session.applySettings(next);
    if (changed.isEmpty) return;
    final app = ref.read(appControllerProvider);
    _session.profile.settings.addAll(changed);
    app.saveSessionProfile(widget.request.targetDeviceId, _session.profile);
    app.updateSettingsFromSession(changed);
    setState(() {});
  }

  void _toggleControlMode() {
    final cur = _session.settings;
    final nextMode = cur.controlMode == ControlMode.directTouch
        ? ControlMode.precisionMouse
        : ControlMode.directTouch;
    _updateSettings(cur.copyWith(controlMode: nextMode));
  }

  void _openPanel() {
    setState(() {
      _keyboardMode = KeyboardOverlayMode.none;
      _panelOpen = true;
    });
  }

  void _closePanel() {
    if (_panelOpen) setState(() => _panelOpen = false);
  }

  void _setKeyboardMode(KeyboardOverlayMode mode) {
    setState(() {
      if (mode != KeyboardOverlayMode.none) _panelOpen = false;
      _keyboardMode = mode;
    });
  }

  @override
  Widget build(BuildContext context) {
    final settings = _session.settings;

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop) return;
        if (_panelOpen) {
          _closePanel();
          return;
        }
        if (_keyboardMode != KeyboardOverlayMode.none) {
          setState(() => _keyboardMode = KeyboardOverlayMode.none);
          return;
        }
        await _exitSession();
      },
      child: Scaffold(
        backgroundColor: Colors.black,
        resizeToAvoidBottomInset: false,
        body: SessionView(
          controller: _session,
          signals: _signals,
          settings: settings,
          panelOpen: _panelOpen,
          keyboardMode: _keyboardMode,
          onOpenPanel: _openPanel,
          onClosePanel: _closePanel,
          onToggleControlMode: _toggleControlMode,
          onKeyboardModeChanged: _setKeyboardMode,
          onSettingsChanged: _updateSettings,
          onDisconnect: _exitSession,
          onRetry: _startConnect,
        ),
      ),
    );
  }
}
