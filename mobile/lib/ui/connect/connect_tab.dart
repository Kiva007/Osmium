import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_miuix/miuix.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/models/device_identity.dart';
import '../../core/models/osmium_settings.dart';
import '../../core/theme/osmium_motion.dart';
import '../../core/theme/osmium_theme.dart';
import '../../services/session/remote_session_controller.dart';
import '../../services/signaling/lan_discovery.dart';
import '../../state/app_controller.dart';
import '../shared/home_widgets.dart';
import '../shared/session_launcher.dart';
import '../widgets/osmium_motion_widgets.dart';

class ConnectTab extends ConsumerStatefulWidget {
  const ConnectTab({
    super.key,
    required this.onConnect,
    required this.bottomInset,
  });

  final SessionLauncher onConnect;
  final double bottomInset;

  @override
  ConsumerState<ConnectTab> createState() => _ConnectTabState();
}

class _ConnectTabState extends ConsumerState<ConnectTab> {
  final _deviceIdCtrl = TextEditingController();
  final _accessCodeCtrl = TextEditingController();
  final _lanIpCtrl = TextEditingController();
  final _deviceIdShake = GlobalKey<OsmiumShakeState>();
  final _connectButtonKey = GlobalKey();
  final Map<String, GlobalKey> _historyKeys = {};
  bool _scrolled = false;
  bool _viewOnly = false;
  bool _obscureAccess = true;
  bool _formattingDeviceId = false;
  bool _formattingAccessCode = false;
  bool _launching = false;
  String? _error;

  /// 局域网模式状态：手动 IP + 发现列表 + 访问码（复用 _accessCodeCtrl）.
  bool _lanMode = false;
  LanHostInfo? _selectedLanHost;
  String? _lanError;

  GlobalKey _historyKey(String deviceId) =>
      _historyKeys.putIfAbsent(deviceId, GlobalKey.new);

  @override
  void initState() {
    super.initState();
    _deviceIdCtrl.addListener(_formatDeviceIdField);
    _accessCodeCtrl.addListener(_normalizeAccessCodeField);
    _lanIpCtrl.addListener(_onLanIpEdited);
  }

  @override
  void dispose() {
    _deviceIdCtrl.removeListener(_formatDeviceIdField);
    _accessCodeCtrl.removeListener(_normalizeAccessCodeField);
    _lanIpCtrl.removeListener(_onLanIpEdited);
    _deviceIdCtrl.dispose();
    _accessCodeCtrl.dispose();
    _lanIpCtrl.dispose();
    super.dispose();
  }

  /// 手动改 IP 后，之前点的发现结果不再对应这台主机，取消选中
  ///（避免把旧设备码/设备名带进新请求）.
  void _onLanIpEdited() {
    if (!mounted) return;
    setState(() {
      final selected = _selectedLanHost;
      if (selected != null && _lanIpCtrl.text.trim() != selected.endpoint) {
        _selectedLanHost = null;
      }
    });
  }

  void _setLanMode(bool lan) {
    if (_lanMode == lan) return;
    setState(() {
      _lanMode = lan;
      _error = null;
      _lanError = null;
    });
    if (lan) {
      final app = ref.read(appControllerProvider);
      if (app.lanLastScanAt == null && !app.lanDiscovering) {
        unawaited(app.refreshLanHosts());
      }
    }
  }

  void _selectLanHost(LanHostInfo host) {
    OsmiumHaptics.selection();
    setState(() {
      _selectedLanHost = host;
      _lanIpCtrl.text = host.endpoint;
      _lanError = null;
    });
  }

  void _connectLanNow() {
    if (_launching) return;
    final endpoint = LanAddress.tryParseEndpoint(_lanIpCtrl.text);
    if (endpoint == null) {
      setState(
        () => _lanError = '请输入正确的局域网 IP，如 192.168.1.10（默认端口 47800）',
      );
      return;
    }
    final invalid = LanAddress.validateEndpoint(endpoint.host, endpoint.port);
    if (invalid != null) {
      setState(() => _lanError = invalid);
      return;
    }
    final accessCode = DeviceIdentity.normalizeAccessCode(_accessCodeCtrl.text);
    if (accessCode.isEmpty) {
      setState(() => _lanError = '请输入访问码');
      return;
    }
    final selected = _selectedLanHost;
    final matched =
        selected != null && selected.host == endpoint.host ? selected : null;
    setState(() => _lanError = null);
    _launch(
      SessionConnectRequest(
        targetDeviceId: matched?.deviceId ?? '',
        targetDeviceName:
            matched?.displayName ?? '局域网主机 (${endpoint.host})',
        accessCode: accessCode,
        sameAccount: false,
        viewOnly: _viewOnly,
        isLan: true,
        lanHost: endpoint.host,
        lanPort: endpoint.port,
      ),
      sourceKey: _connectButtonKey,
    );
  }

  void _formatDeviceIdField() {
    if (_formattingDeviceId) return;
    final digits = DeviceIdentity.normalizeDeviceId(_deviceIdCtrl.text);
    final clipped = digits.length > 9 ? digits.substring(0, 9) : digits;
    final formatted = DeviceIdentity.formatDeviceId(clipped);
    if (_deviceIdCtrl.text != formatted) {
      _formattingDeviceId = true;
      _deviceIdCtrl.value = TextEditingValue(
        text: formatted,
        selection: TextSelection.collapsed(offset: formatted.length),
      );
      _formattingDeviceId = false;
    }
    if (!mounted) return;
    setState(() {
      if (_error != null && clipped.length == 9) _error = null;
    });
  }

  void _normalizeAccessCodeField() {
    if (_formattingAccessCode) return;
    final current = _accessCodeCtrl.text;
    final normalized = current.toUpperCase();
    if (normalized != current) {
      _formattingAccessCode = true;
      final offset = _accessCodeCtrl.selection.baseOffset.clamp(
        0,
        normalized.length,
      );
      _accessCodeCtrl.value = TextEditingValue(
        text: normalized,
        selection: TextSelection.collapsed(offset: offset),
      );
      _formattingAccessCode = false;
    }
    if (!mounted) return;
    setState(() {});
  }

  Future<void> _pasteDeviceId() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text ?? '';
    final digits = DeviceIdentity.normalizeDeviceId(text);
    if (digits.isNotEmpty) {
      final clipped = digits.length > 9 ? digits.substring(0, 9) : digits;
      _deviceIdCtrl.text = DeviceIdentity.formatDeviceId(clipped);
    }
  }

  void _connectNow() {
    if (_launching) return;
    final digits = DeviceIdentity.normalizeDeviceId(_deviceIdCtrl.text);
    if (digits.length != 9) {
      HapticFeedback.mediumImpact();
      _deviceIdShake.currentState?.shake();
      setState(() => _error = '请输入9位设备码');
      return;
    }
    final app = ref.read(appControllerProvider);
    final matched = app.accountDevices
        .where((d) => d.deviceId == digits)
        .firstOrNull;
    final accessCode = DeviceIdentity.normalizeAccessCode(_accessCodeCtrl.text);
    final sameAccount = matched != null && accessCode.isEmpty;

    _launch(
      SessionConnectRequest(
        targetDeviceId: digits,
        targetDeviceName:
            matched?.displayName ?? DeviceIdentity.formatDeviceId(digits),
        accessCode: accessCode,
        sameAccount: sameAccount,
        viewOnly: _viewOnly,
      ),
      sourceKey: _connectButtonKey,
    );
  }

  void _connectHistory(ConnectionHistoryEntry entry) {
    if (_launching) return;
    _deviceIdCtrl.text = DeviceIdentity.formatDeviceId(entry.deviceId);
    _accessCodeCtrl.text = entry.savedAccessCode;
    _launch(
      SessionConnectRequest(
        targetDeviceId: entry.deviceId,
        targetDeviceName: entry.deviceName,
        accessCode: entry.savedAccessCode,
        sameAccount: entry.sameAccount,
        viewOnly: _viewOnly,
      ),
      sourceKey: _historyKey(entry.deviceId),
    );
  }

  void _launch(SessionConnectRequest request, {GlobalKey? sourceKey}) {
    setState(() => _launching = true);
    widget.onConnect(request, sourceKey: sourceKey);
    Future<void>.delayed(OsmiumMotion.containerTransform).then((_) {
      if (mounted) setState(() => _launching = false);
    });
  }

  Widget _buildLanCard() {
    final app = ref.watch(appControllerProvider);
    final theme = MiuixTheme.of(context);
    final colors = theme.colors;
    final isDark = theme.brightness == Brightness.dark;
    final encryptionOn = app.settings.enableEncryption;

    return OsmiumSurfaceCard(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          MiuixTextField(
            cornerRadius: OsmiumFieldDefaults.cornerRadius,
            controller: _lanIpCtrl,
            label: '主机 IP（局域网）',
            singleLine: true,
            keyboardType: TextInputType.text,
            textInputAction: TextInputAction.next,
            insideMargin: const EdgeInsets.symmetric(
              horizontal: 12,
              vertical: 11,
            ),
            textStyle: OsmiumTheme.monoStyle(
              fontSize: 17,
              fontWeight: FontWeight.w600,
              letterSpacing: 0.6,
              color: colors.onSurface,
            ),
            trailingIcon: _lanIpCtrl.text.isNotEmpty
                ? MiuixIconButton(
                    onPressed: () {
                      _lanIpCtrl.clear();
                      OsmiumHaptics.selection();
                    },
                    minWidth: 34,
                    minHeight: 34,
                    child: Icon(
                      Icons.close_rounded,
                      size: 18,
                      color: colors.onSurfaceVariantSummary,
                    ),
                  )
                : null,
          ),
          const SizedBox(height: 12),
          MiuixTextField(
            cornerRadius: OsmiumFieldDefaults.cornerRadius,
            insideMargin: OsmiumFieldDefaults.floatingMargin,
            controller: _accessCodeCtrl,
            label: '访问密码',
            singleLine: true,
            obscureText: _obscureAccess,
            textCapitalization: TextCapitalization.characters,
            textInputAction: TextInputAction.done,
            onSubmitted: (_) => _connectLanNow(),
            textStyle: OsmiumTheme.monoStyle(
              fontSize: 16,
              fontWeight: FontWeight.w500,
              letterSpacing: 1.2,
              color: colors.onSurface,
            ),
            trailingIcon: MiuixIconButton(
              onPressed: () {
                setState(() => _obscureAccess = !_obscureAccess);
                OsmiumHaptics.selection();
              },
              minWidth: 34,
              minHeight: 34,
              child: Icon(
                _obscureAccess
                    ? Icons.visibility_off_outlined
                    : Icons.visibility_outlined,
                size: 18,
                color: colors.onSurfaceVariantSummary,
              ),
            ),
          ),
          const SizedBox(height: 14),
          Row(
            children: [
              _ViewOnlyChip(
                selected: _viewOnly,
                onTap: () {
                  OsmiumHaptics.selection();
                  setState(() => _viewOnly = !_viewOnly);
                },
              ),
              const Spacer(),
              Tooltip(
                message: encryptionOn ? '端到端加密已开启' : '端到端加密已关闭',
                child: OsmiumIconTile(
                  icon: encryptionOn
                      ? Icons.lock_rounded
                      : Icons.lock_open_rounded,
                  size: 34,
                  radius: 11,
                  background: encryptionOn
                      ? colors.tertiaryContainer
                      : OsmiumColors.warnBg(isDark),
                  foreground: encryptionOn
                      ? colors.onTertiaryContainer
                      : OsmiumColors.warnFg(isDark),
                ),
              ),
            ],
          ),
          OsmiumAnimatedReveal(
            visible: _lanError != null,
            child: Padding(
              padding: const EdgeInsets.only(top: 12),
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: OsmiumColors.dangerBg(isDark),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: MiuixText(
                  _lanError ?? '',
                  style: theme.textStyles.body2,
                  color: OsmiumColors.dangerFg(isDark),
                ),
              ),
            ),
          ),
          const SizedBox(height: 16),
          SizedBox(
            key: _connectButtonKey,
            width: double.infinity,
            child: MiuixButton(
              onPressed: _connectLanNow,
              colors: MiuixButtonDefaults.buttonColorsPrimary(context),
              minWidth: 0,
              minHeight: 44,
              child: _launching
                  ? SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(
                        strokeWidth: 2.2,
                        color: colors.onPrimary,
                      ),
                    )
                  : Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.lan_rounded,
                          size: 19,
                          color: colors.onPrimary,
                        ),
                        const SizedBox(width: 6),
                        const Text(
                          '连接局域网主机',
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                    ),
            ),
          ),
          const SizedBox(height: 12),
          MiuixText(
            '局域网模式无需登录账号，直连主机 47800 端口；仅支持私网地址。',
            style: theme.textStyles.body2,
            color: colors.onSurfaceVariantSummary,
          ),
        ],
      ),
    );
  }

  Widget _buildLanDiscovery() {
    final app = ref.watch(appControllerProvider);
    final theme = MiuixTheme.of(context);
    final colors = theme.colors;
    final hosts = app.lanHosts;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        OsmiumSectionHeader(
          '局域网内发现的主机',
          trailing: app.lanDiscovering
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : MiuixIconButton(
                  onPressed: () => unawaited(app.refreshLanHosts()),
                  minWidth: 34,
                  minHeight: 34,
                  child: Icon(
                    Icons.refresh_rounded,
                    size: 18,
                    color: colors.onSurfaceVariantSummary,
                  ),
                ),
        ),
        OsmiumSurfaceCard(
          child: hosts.isEmpty
              ? Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 14,
                  ),
                  child: MiuixText(
                    app.lanLastScanAt == null
                        ? '正在扫描局域网内的主机…'
                        : '未发现主机：请确认主机已开启局域网模式并在同一 Wi-Fi 下，或手动输入 IP。',
                    style: theme.textStyles.body2,
                    color: colors.onSurfaceVariantSummary,
                  ),
                )
              : Column(
                  children: [
                    for (var i = 0; i < hosts.length; i++) ...[
                      if (i > 0) const OsmiumCardDivider(),
                      _LanHostRow(
                        host: hosts[i],
                        selected:
                            _selectedLanHost?.dedupKey == hosts[i].dedupKey,
                        onTap: () => _selectLanHost(hosts[i]),
                      ),
                    ],
                  ],
                ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final app = ref.watch(appControllerProvider);
    final theme = MiuixTheme.of(context);
    final colors = theme.colors;
    final isDark = theme.brightness == Brightness.dark;
    final topPad = MediaQuery.paddingOf(context).top;
    final headerHeight = topPad + OsmiumTopHeader.barHeight;
    final keyboardInset = MediaQuery.viewInsetsOf(context).bottom;
    final scrollBottom = keyboardInset > 0 ? 20.0 : widget.bottomInset + 24;

    final digits = DeviceIdentity.normalizeDeviceId(_deviceIdCtrl.text);
    final matched = digits.length == 9
        ? app.accountDevices.where((d) => d.deviceId == digits).firstOrNull
        : null;
    final accessCodeEmpty = DeviceIdentity.normalizeAccessCode(
      _accessCodeCtrl.text,
    ).isEmpty;
    final sameAccount = matched != null && accessCodeEmpty;
    final encryptionOn = app.settings.enableEncryption;

    return MiuixScaffold(
      content: (_) {
        return Stack(
          children: [
            Padding(
              padding: EdgeInsets.only(bottom: keyboardInset),
              child: NotificationListener<ScrollNotification>(
                onNotification: (n) {
                  if (n.metrics.axis == Axis.vertical) {
                    final next = n.metrics.pixels > 4;
                    if (next != _scrolled) {
                      setState(() => _scrolled = next);
                    }
                  }
                  return false;
                },
                child: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 720),
                    child: ListView(
                      keyboardDismissBehavior:
                          ScrollViewKeyboardDismissBehavior.onDrag,
                      physics: const AlwaysScrollableScrollPhysics(
                        parent: BouncingScrollPhysics(),
                      ),
                      padding: EdgeInsets.fromLTRB(
                        16,
                        headerHeight + 8,
                        16,
                        scrollBottom,
                      ),
                      children: [
                        _ModeSwitch(
                          lanMode: _lanMode,
                          onChanged: _setLanMode,
                        ),
                        const SizedBox(height: 12),
                        if (_lanMode) ...[
                          _buildLanCard(),
                          const SizedBox(height: 16),
                          _buildLanDiscovery(),
                        ],
                        if (!_lanMode)
                          OsmiumSurfaceCard(
                            padding: const EdgeInsets.all(16),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              OsmiumShake(
                                key: _deviceIdShake,
                                child: MiuixTextField(
                                  cornerRadius:
                                      OsmiumFieldDefaults.cornerRadius,
                                  controller: _deviceIdCtrl,
                                  label: '9位设备码',
                                  singleLine: true,
                                  keyboardType: TextInputType.number,
                                  textInputAction: TextInputAction.next,
                                  insideMargin: const EdgeInsets.symmetric(
                                    horizontal: 12,
                                    vertical: 11,
                                  ),
                                  textStyle: OsmiumTheme.monoStyle(
                                    fontSize: 20,
                                    fontWeight: FontWeight.w600,
                                    letterSpacing: 1.8,
                                    color: colors.onSurface,
                                  ),
                                  trailingIcon: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      MiuixIconButton(
                                        onPressed: _pasteDeviceId,
                                        minWidth: 34,
                                        minHeight: 34,
                                        child: Icon(
                                          Icons.content_paste_rounded,
                                          size: 18,
                                          color: colors.onSurfaceVariantSummary,
                                        ),
                                      ),
                                      if (_deviceIdCtrl.text.isNotEmpty)
                                        MiuixIconButton(
                                          onPressed: () {
                                            _deviceIdCtrl.clear();
                                            OsmiumHaptics.selection();
                                          },
                                          minWidth: 34,
                                          minHeight: 34,
                                          child: Icon(
                                            Icons.close_rounded,
                                            size: 18,
                                            color:
                                                colors.onSurfaceVariantSummary,
                                          ),
                                        ),
                                    ],
                                  ),
                                ),
                              ),
                              const SizedBox(height: 12),
                              MiuixTextField(
                                cornerRadius: OsmiumFieldDefaults.cornerRadius,
                                insideMargin:
                                    OsmiumFieldDefaults.floatingMargin,
                                controller: _accessCodeCtrl,
                                label: '访问密码',
                                singleLine: true,
                                obscureText: _obscureAccess,
                                textCapitalization:
                                    TextCapitalization.characters,
                                textInputAction: TextInputAction.done,
                                onSubmitted: (_) => _connectNow(),
                                textStyle: OsmiumTheme.monoStyle(
                                  fontSize: 16,
                                  fontWeight: FontWeight.w500,
                                  letterSpacing: 1.2,
                                  color: colors.onSurface,
                                ),
                                trailingIcon: MiuixIconButton(
                                  onPressed: () {
                                    setState(
                                      () => _obscureAccess = !_obscureAccess,
                                    );
                                    OsmiumHaptics.selection();
                                  },
                                  minWidth: 34,
                                  minHeight: 34,
                                  child: Icon(
                                    _obscureAccess
                                        ? Icons.visibility_off_outlined
                                        : Icons.visibility_outlined,
                                    size: 18,
                                    color: colors.onSurfaceVariantSummary,
                                  ),
                                ),
                              ),
                              const SizedBox(height: 14),
                              Row(
                                children: [
                                  _ViewOnlyChip(
                                    selected: _viewOnly,
                                    onTap: () {
                                      OsmiumHaptics.selection();
                                      setState(() => _viewOnly = !_viewOnly);
                                    },
                                  ),
                                  const Spacer(),
                                  if (sameAccount) ...[
                                    OsmiumStatusPill(
                                      label: '免密',
                                      icon: Icons.lock_open_rounded,
                                      background: colors.tertiaryContainer,
                                      foreground: colors.onTertiaryContainer,
                                    ),
                                    const SizedBox(width: 8),
                                  ],
                                  Tooltip(
                                    message: encryptionOn
                                        ? '端到端加密已开启'
                                        : '端到端加密已关闭',
                                    child: OsmiumIconTile(
                                      icon: encryptionOn
                                          ? Icons.lock_rounded
                                          : Icons.lock_open_rounded,
                                      size: 34,
                                      radius: 11,
                                      background: encryptionOn
                                          ? colors.tertiaryContainer
                                          : OsmiumColors.warnBg(isDark),
                                      foreground: encryptionOn
                                          ? colors.onTertiaryContainer
                                          : OsmiumColors.warnFg(isDark),
                                    ),
                                  ),
                                ],
                              ),
                              OsmiumAnimatedReveal(
                                visible: _error != null,
                                child: Padding(
                                  padding: const EdgeInsets.only(top: 12),
                                  child: Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 12,
                                      vertical: 8,
                                    ),
                                    decoration: BoxDecoration(
                                      color: OsmiumColors.dangerBg(isDark),
                                      borderRadius: BorderRadius.circular(12),
                                    ),
                                    child: MiuixText(
                                      _error ?? '请输入9位设备码',
                                      style: theme.textStyles.body2,
                                      color: OsmiumColors.dangerFg(isDark),
                                    ),
                                  ),
                                ),
                              ),
                              const SizedBox(height: 16),
                              SizedBox(
                                key: _connectButtonKey,
                                width: double.infinity,
                                child: MiuixButton(
                                  onPressed: _connectNow,
                                  colors:
                                      MiuixButtonDefaults.buttonColorsPrimary(
                                        context,
                                      ),
                                  minWidth: 0,
                                  minHeight: 44,
                                  child: AnimatedSwitcher(
                                    duration: OsmiumMotion.durationOr(
                                      context,
                                      OsmiumMotion.small,
                                    ),
                                    switchInCurve:
                                        MiuixMotion.standardDecelerate,
                                    switchOutCurve:
                                        MiuixMotion.standardAccelerate,
                                    transitionBuilder: (child, animation) =>
                                        FadeTransition(
                                          opacity: animation,
                                          child: ScaleTransition(
                                            scale: Tween<double>(
                                              begin: 0.9,
                                              end: 1,
                                            ).animate(animation),
                                            child: child,
                                          ),
                                        ),
                                    child: _launching
                                        ? SizedBox(
                                            key: const ValueKey('launching'),
                                            width: 20,
                                            height: 20,
                                            child: CircularProgressIndicator(
                                              strokeWidth: 2.2,
                                              color: colors.onPrimary,
                                            ),
                                          )
                                        : Row(
                                            key: const ValueKey('idle'),
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              Icon(
                                                Icons.bolt_rounded,
                                                size: 19,
                                                color: colors.onPrimary,
                                              ),
                                              const SizedBox(width: 6),
                                              const Text(
                                                '立即连接',
                                                style: TextStyle(
                                                  fontSize: 16,
                                                  fontWeight: FontWeight.w600,
                                                ),
                                              ),
                                            ],
                                          ),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                        if (!_lanMode && app.history.isNotEmpty) ...[
                          const OsmiumSectionHeader('最近连接'),
                          OsmiumSurfaceCard(
                            child: Column(
                              children: [
                                for (
                                  int i = 0;
                                  i < app.history.length;
                                  i++
                                ) ...[
                                  if (i > 0) const OsmiumCardDivider(),
                                  Builder(
                                    builder: (_) {
                                      final entry = app.history[i];
                                      final matched = app.accountDevices
                                          .where(
                                            (d) =>
                                                d.deviceId == entry.deviceId,
                                          )
                                          .firstOrNull;
                                      return _HistoryRow(
                                        key: _historyKey(entry.deviceId),
                                        entry: entry,
                                        wallpaperPath: app.wallpaperPathFor(
                                          entry.deviceId,
                                        ),
                                        offline:
                                            matched != null &&
                                            !matched.isOnline,
                                        onTap: () => _connectHistory(entry),
                                        onDelete: () => app.removeHistoryEntry(
                                          entry.deviceId,
                                        ),
                                      );
                                    },
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ),
            ),
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              child: OsmiumTopHeader(title: '连接', scrolled: _scrolled),
            ),
          ],
        );
      },
    );
  }
}

/// 云端 / 局域网模式切换（只影响本页的连接入口，不动账号状态）.
class _ModeSwitch extends StatelessWidget {
  const _ModeSwitch({required this.lanMode, required this.onChanged});

  final bool lanMode;
  final void Function(bool lan) onChanged;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Expanded(
          child: _ModeChip(
            label: '云端连接',
            icon: Icons.cloud_rounded,
            selected: !lanMode,
            onTap: () => onChanged(false),
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: _ModeChip(
            label: '局域网',
            icon: Icons.lan_rounded,
            selected: lanMode,
            onTap: () => onChanged(true),
          ),
        ),
      ],
    );
  }
}

class _ModeChip extends StatelessWidget {
  const _ModeChip({
    required this.label,
    required this.icon,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final IconData icon;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = MiuixTheme.of(context).colors;
    final background = selected ? colors.primary : colors.secondaryContainer;
    final foreground = selected ? colors.onPrimary : colors.onSecondaryContainer;

    return MiuixPressable(
      onPressed: onTap,
      borderRadius: BorderRadius.circular(14),
      feedbackType: MiuixPressFeedbackType.sink,
      sinkAmount: 0.96,
      child: AnimatedContainer(
        duration: OsmiumMotion.durationOr(context, OsmiumMotion.small),
        curve: MiuixMotion.standardDecelerate,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
        decoration: ShapeDecoration(
          color: background,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
          ),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(icon, size: 17, color: foreground),
            const SizedBox(width: 6),
            Text(
              label,
              style: TextStyle(
                fontFamily: OsmiumTheme.fontFamily,
                fontSize: 14,
                fontWeight: FontWeight.w600,
                color: foreground,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 发现到的一台局域网主机行：点选后填入 IP 并记住设备码/设备名.
class _LanHostRow extends StatelessWidget {
  const _LanHostRow({
    required this.host,
    required this.selected,
    required this.onTap,
  });

  final LanHostInfo host;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = MiuixTheme.of(context);
    final colors = theme.colors;
    return MiuixPressable(
      onPressed: onTap,
      child: Container(
        color: selected
            ? colors.primary.withValues(alpha: 0.08)
            : Colors.transparent,
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
        child: Row(
          children: [
            OsmiumIconTile(
              icon: Icons.desktop_windows_rounded,
              size: 40,
              radius: 12,
              background: colors.secondaryContainer,
              foreground: colors.onSecondaryContainer,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  MiuixText(
                    host.displayName,
                    style: theme.textStyles.body1,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  const SizedBox(height: 3),
                  Text(
                    '${host.endpoint} · 版本 ${host.version.isNotEmpty ? host.version : '未知'}'
                    '${host.versionSupported ? '' : '（版本可能不兼容）'}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: OsmiumTheme.monoStyle(
                      fontSize: 12,
                      color: colors.onSurfaceVariantSummary,
                    ),
                  ),
                ],
              ),
            ),
            if (selected)
              Icon(Icons.check_circle_rounded, size: 20, color: colors.primary),
          ],
        ),
      ),
    );
  }
}

class _ViewOnlyChip extends StatelessWidget {
  const _ViewOnlyChip({required this.selected, required this.onTap});

  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = MiuixTheme.of(context).colors;
    final background = selected ? colors.primary : colors.secondaryContainer;
    final foreground = selected
        ? colors.onPrimary
        : colors.onSecondaryContainer;
    final reduced = OsmiumMotion.reduced(context);

    return MiuixPressable(
      onPressed: onTap,
      borderRadius: BorderRadius.circular(999),
      feedbackType: MiuixPressFeedbackType.sink,
      sinkAmount: 0.96,
      child: TweenAnimationBuilder<double>(
        key: ValueKey(selected),
        tween: Tween<double>(begin: reduced ? 1 : 0.92, end: 1),
        duration: reduced ? Duration.zero : const Duration(milliseconds: 300),
        curve: SpringCurve(damping: 0.55, response: 0.3),
        builder: (context, scale, child) =>
            Transform.scale(scale: scale, child: child),
        child: AnimatedContainer(
          duration: OsmiumMotion.durationOr(context, OsmiumMotion.small),
          curve: MiuixMotion.standardDecelerate,
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          decoration: ShapeDecoration(
            color: background,
            shape: const StadiumBorder(),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                selected ? Icons.visibility_rounded : Icons.visibility_outlined,
                size: 16,
                color: foreground,
              ),
              const SizedBox(width: 6),
              Text(
                '仅观看',
                style: TextStyle(
                  fontFamily: OsmiumTheme.fontFamily,
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: foreground,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _HistoryRow extends StatefulWidget {
  const _HistoryRow({
    super.key,
    required this.entry,
    this.wallpaperPath,
    this.offline = false,
    required this.onTap,
    required this.onDelete,
  });

  final ConnectionHistoryEntry entry;
  final String? wallpaperPath;
  final bool offline;
  final VoidCallback onTap;
  final VoidCallback onDelete;

  @override
  State<_HistoryRow> createState() => _HistoryRowState();
}

class _HistoryRowState extends State<_HistoryRow> {
  bool _removing = false;

  void _delete() {
    if (_removing) return;
    OsmiumHaptics.selection();
    setState(() => _removing = true);
  }

  @override
  Widget build(BuildContext context) {
    final theme = MiuixTheme.of(context);
    final colors = theme.colors;
    final entry = widget.entry;
    final offline = widget.offline;
    final hasWallpaper =
        widget.wallpaperPath != null && widget.wallpaperPath!.isNotEmpty;

    Widget buildFallbackIcon() => OsmiumIconTile(
      icon: Icons.desktop_windows_rounded,
      size: 40,
      radius: 12,
      background: offline
          ? colors.onSurface.withValues(alpha: 0.08)
          : colors.secondaryContainer,
      foreground: offline
          ? colors.onSurfaceVariantSummary.withValues(alpha: 0.72)
          : colors.onSecondaryContainer,
    );

    Widget leading = hasWallpaper
        ? ClipRRect(
            borderRadius: BorderRadius.circular(10),
            child: Image.file(
              File(widget.wallpaperPath!),
              width: 44,
              height: 36,
              fit: BoxFit.cover,
              gaplessPlayback: true,
              errorBuilder: (_, _, _) => buildFallbackIcon(),
            ),
          )
        : buildFallbackIcon();

    if (offline && hasWallpaper) {
      leading = ColorFiltered(
        colorFilter: OsmiumColors.grayscaleFilter,
        child: Opacity(opacity: 0.78, child: leading),
      );
    }

    return OsmiumCollapse(
      collapsed: _removing,
      onCollapsed: widget.onDelete,
      child: MiuixPressable(
        onPressed: widget.onTap,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 8, 12),
          child: Row(
            children: [
              leading,
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    MiuixText(
                      entry.deviceName,
                      style: offline
                          ? theme.textStyles.body1.copyWith(
                              color: colors.onSurfaceVariantSummary,
                            )
                          : theme.textStyles.body1,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    const SizedBox(height: 3),
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            DeviceIdentity.formatDeviceId(entry.deviceId),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: OsmiumTheme.monoStyle(
                              fontSize: 12,
                              color: offline
                                  ? colors.onSurfaceVariantSummary.withValues(
                                      alpha: 0.72,
                                    )
                                  : colors.onSurfaceVariantSummary,
                            ),
                          ),
                        ),
                        if (entry.sameAccount) ...[
                          const SizedBox(width: 8),
                          OsmiumStatusPill(
                            label: '免密',
                            icon: Icons.lock_open_rounded,
                            background: offline
                                ? colors.onSurface.withValues(alpha: 0.08)
                                : colors.tertiaryContainer,
                            foreground: offline
                                ? colors.onSurfaceVariantSummary.withValues(
                                    alpha: 0.78,
                                  )
                                : colors.onTertiaryContainer,
                            fontSize: 10,
                          ),
                        ],
                      ],
                    ),
                  ],
                ),
              ),
              Tooltip(
                message: '删除记录',
                child: MiuixIconButton(
                  onPressed: _delete,
                  minWidth: 36,
                  minHeight: 36,
                  child: Icon(
                    Icons.close_rounded,
                    size: 18,
                    color: colors.onSurfaceVariantSummary,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
