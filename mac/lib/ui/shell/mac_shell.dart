import 'dart:async';
import 'dart:io' show FileSystemException;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/cupertino.dart' show CupertinoIcons;
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:macos_glass/macos_glass.dart';
import 'package:macos_ui/macos_ui.dart';

import '../../core/models/account_models.dart';
import '../../core/models/device_identity.dart';
import '../../services/network/mac_update_service.dart';
import '../../services/session/remote_session_controller.dart';
import '../../services/signaling/signaling_client.dart';
import '../../state/app_controller.dart';
import '../account/account_page.dart';
import '../connect/connect_page.dart';
import '../devices/peer_device_page.dart';
import '../devices/local_device_page.dart';
import '../gamepad/gamepad_page.dart';
import '../quick_launch/quick_launch_page.dart';
import '../session/remote_session_page.dart';
import '../settings/settings_page.dart';
import '../theme/osmium_mac_theme.dart';
import '../widgets/osmium_dialogs.dart';
import '../widgets/osmium_card.dart';
import 'shell_scope.dart';

/// Main window: Windows-client navigation (same-account devices, remote
/// assistance tools, account and settings in the footer) on a native macOS
/// sidebar.
class MacShell extends ConsumerStatefulWidget {
  const MacShell({super.key, this.disableWallpaperTinting = false});

  final bool disableWallpaperTinting;

  @override
  ConsumerState<MacShell> createState() => _MacShellState();
}

class _MacShellState extends ConsumerState<MacShell>
    with WidgetsBindingObserver {
  ShellDestination _destination = ShellDestination.localDevice;
  bool _sessionOpen = false;
  StreamSubscription<void>? _unreachableSub;
  bool _unreachableShown = false;
  bool _checkingUpdate = false;
  late final _host = ref.read(appControllerProvider).host;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final app = ref.read(appControllerProvider);
    _unreachableSub = app.serverUnreachable.listen((_) => _showUnreachable());
    _host.confirmIncoming = _confirmIncoming;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      await app.initialize();
      if (!mounted) return;
      _applyGamepadConfig();
      unawaited(_checkForUpdate());
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _unreachableSub?.cancel();
    if (_host.confirmIncoming == _confirmIncoming) _host.confirmIncoming = null;
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final app = ref.read(appControllerProvider);
    if (state == AppLifecycleState.resumed) {
      app.setAppLifecycleState(true);
      unawaited(app.onAppResumed());
    } else if (state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused) {
      app.setAppLifecycleState(false);
    }
  }

  void _applyGamepadConfig() {
    final s = ref.read(appControllerProvider).settings;
    unawaited(
      ref
          .read(platformBridgeProvider)
          .configureGamepad(
            swapFaceButtons: s.swapFaceButtons,
            background: s.backgroundGamepad,
          ),
    );
  }

  Future<void> _showUnreachable() async {
    if (_unreachableShown || !mounted) return;
    _unreachableShown = true;
    final retry = await showOsmiumConfirm(
      context,
      title: '无法连接服务器',
      confirmLabel: '重试',
    );
    _unreachableShown = false;
    if (retry && mounted) ref.read(appControllerProvider).retrySignaling();
  }

  /// Windows `ConfirmIncomingConnectionOnUiAsync`.
  Future<bool> _confirmIncoming(IncomingConnectEvent request) async {
    await ref.read(platformBridgeProvider).showMainWindow();
    if (!mounted) return false;
    final ip = request.observedClientIp.isEmpty
        ? '未知'
        : request.observedClientIp;
    return showOsmiumConfirm(
      context,
      title: '收到远程控制请求',
      message:
          '设备 "${request.clientName}" - '
          '${DeviceIdentity.formatDeviceId(request.clientId)}请求远程控制本机。\n'
          '来源IP: $ip\n\n是否允许建立连接？',
      confirmLabel: '允许接入',
      cancelLabel: '拒绝',
    );
  }

  void _navigate(ShellDestination d) {
    if (d == _destination) return;
    setState(() => _destination = d);
  }

  Future<void> _openSession(SessionConnectRequest request) async {
    if (_sessionOpen) return;
    final host = ref.read(appControllerProvider).host;
    if (!host.beginControllerSession()) {
      OsmiumToast.show(context, '请先断开当前的受控连接');
      return;
    }
    setState(() => _sessionOpen = true);
    try {
      await Navigator.of(context).push<void>(
        PageRouteBuilder<void>(
          opaque: true,
          transitionDuration: const Duration(milliseconds: 220),
          reverseTransitionDuration: const Duration(milliseconds: 160),
          pageBuilder: (_, _, _) => RemoteSessionPage(request: request),
          transitionsBuilder: (_, animation, _, child) =>
              FadeTransition(opacity: animation, child: child),
        ),
      );
    } finally {
      host.endControllerSession();
      if (mounted) {
        setState(() => _sessionOpen = false);
        unawaited(_checkForUpdate());
      }
    }
  }

  /// Startup / post-session update notice; each version is announced once.
  Future<void> _checkForUpdate() async {
    if (_checkingUpdate) return;
    _checkingUpdate = true;
    try {
      final app = ref.read(appControllerProvider);
      final platform = ref.read(platformBridgeProvider);
      final settings = ref.read(settingsRepositoryProvider);
      final installed = await platform.getAppVersion();
      if (installed == null || _sessionOpen) return;
      final update = await MacUpdate.check(installed, app.signaling.proxy);
      final download = update?.download;
      if (update == null ||
          download == null ||
          !mounted ||
          _sessionOpen ||
          app.host.controllerName != null ||
          await settings.loadLastAnnouncedUpdate() == update.version) {
        return;
      }
      await settings.saveLastAnnouncedUpdate(update.version);
      if (!mounted) return;
      final accepted = await showOsmiumConfirm(
        context,
        title: '发现新版本 ${update.version}',
        message: update.notes,
        confirmLabel: '下载',
      );
      if (!accepted || !mounted) return;
      final opened = await platform.openExternalUrl(download.toString());
      if (!opened && mounted) OsmiumToast.show(context, '无法打开下载链接');
    } catch (_) {
      // Background check: stay silent; Settings offers a manual check.
    } finally {
      _checkingUpdate = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(
      appControllerProvider.select(
        (c) => (
          c.settings.swapFaceButtons,
          c.settings.backgroundGamepad,
          c.settings.multiController,
        ),
      ),
      (_, _) => _applyGamepadConfig(),
    );
    // A peer that vanished from the account falls back to Connect.
    final peers = ref.watch(appControllerProvider.select(_sidebarPeers));
    if (_destination.section == ShellSection.peerDevice &&
        !peers.any((p) => p.deviceId == _destination.deviceId)) {
      _destination = ShellDestination.localDevice;
    }

    final host = ref.watch(appControllerProvider.select((app) => app.host));
    return ShellScope(
      navigate: _navigate,
      openSession: _openSession,
      sessionOpen: _sessionOpen,
      child: ListenableBuilder(
        listenable: host,
        child: MacosWindow(
          disableWallpaperTinting: widget.disableWallpaperTinting,
          sidebar: Sidebar(
            decoration: widget.disableWallpaperTinting
                ? BoxDecoration(color: MacosTheme.of(context).canvasColor)
                : null,
            minWidth: 220,
            startWidth: 230,
            maxWidth: 320,
            top: const _SidebarBrand(),
            bottom: _SidebarFooter(
              destination: _destination,
              onSelect: _navigate,
            ),
            builder: (context, scrollController) => _SidebarList(
              scrollController: scrollController,
              peers: peers,
              destination: _destination,
              onSelect: _navigate,
            ),
          ),
          child: Column(
            children: [
              Expanded(child: _buildPage()),
              ListenableBuilder(
                listenable: host,
                builder: (context, _) {
                  final peer = host.controllerName;
                  if (peer == null) return const SizedBox.shrink();
                  final transfer = host.transfer;
                  return Padding(
                    padding: const EdgeInsets.fromLTRB(24, 0, 24, 12),
                    child: OsmiumCard(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 8,
                      ),
                      child: Row(
                        spacing: 10,
                        children: [
                          const MacosIcon(CupertinoIcons.desktopcomputer),
                          Expanded(
                            child: Text(
                              host.streaming
                                  ? '正在共享屏幕 · $peer'
                                  : '正在连接 · $peer',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          if (transfer != null)
                            Text(
                              transfer.failed
                                  ? '传输失败'
                                  : transfer.completed
                                  ? (transfer.isOutgoing ? '已发送' : '已接收')
                                  : '${(transfer.progress * 100).round()}%',
                            ),
                          if (host.canSendClipboard)
                            MacosTooltip(
                              message: '发送剪贴板',
                              child: MacosIconButton(
                                icon: const MacosIcon(
                                  CupertinoIcons.doc_on_clipboard,
                                ),
                                onPressed: host.sendClipboard,
                              ),
                            ),
                          if (host.canSendFile)
                            MacosTooltip(
                              message: '发送文件',
                              child: MacosIconButton(
                                icon: const MacosIcon(CupertinoIcons.paperclip),
                                onPressed: () async {
                                  final session = host.sessionId;
                                  final result = await FilePicker.platform
                                      .pickFiles(allowMultiple: true);
                                  final paths = result?.paths.nonNulls.toList();
                                  if (paths == null ||
                                      paths.isEmpty ||
                                      host.sessionId != session) {
                                    return;
                                  }
                                  try {
                                    await host.sendFiles(paths);
                                  } on FileSystemException catch (error) {
                                    if (context.mounted) {
                                      OsmiumToast.show(context, error.message);
                                    }
                                  }
                                },
                              ),
                            ),
                          OsmiumButton(
                            controlSize: ControlSize.regular,
                            secondary: true,
                            onPressed: host.disconnect,
                            child: const Text('断开'),
                          ),
                        ],
                      ),
                    ),
                  );
                },
              ),
            ],
          ),
        ),
        builder: (context, child) {
          if (!host.windowLocked) return child!;
          final peer = host.controllerName;
          return MacosWindow(
            key: const ValueKey('host-window-locked'),
            disableWallpaperTinting: widget.disableWallpaperTinting,
            child: Center(
              child: OsmiumCard(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  spacing: 14,
                  children: [
                    const MacosIcon(CupertinoIcons.desktopcomputer, size: 28),
                    Text(
                      '正在共享屏幕 · $peer',
                      style: MacosTheme.of(context).typography.title2,
                    ),
                    OsmiumButton(
                      onPressed: host.disconnect,
                      child: const Text('断开连接'),
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _buildPage() {
    return switch (_destination.section) {
      ShellSection.peerDevice => PeerDevicePage(
        key: ValueKey('peer-${_destination.deviceId}'),
        deviceId: _destination.deviceId!,
      ),
      ShellSection.localDevice => const LocalDevicePage(),
      ShellSection.connect => const ConnectPage(),
      ShellSection.quickLaunch => const QuickLaunchPage(),
      ShellSection.gamepad => const GamepadPage(),
      ShellSection.account => const AccountPage(),
      ShellSection.settings => SettingsPage(
        key: ValueKey('settings-${_destination.tab}'),
        initialTab: _destination.tab,
      ),
    };
  }
}

/// Same-account devices shown in the sidebar, mirroring the Windows
/// `SyncSameAccountPeerNavItems`: logged in, enabled in settings, not this
/// Mac, not hidden.
List<AccountDeviceDto> _sidebarPeers(AppController c) {
  if (!c.isLoggedIn || !c.settings.showSidebarDevices) return const [];
  final localId = DeviceIdentity.normalizeDeviceId(c.identity.deviceId);
  final hidden = c.settings.hiddenSidebarDeviceIds.toSet();
  return c.accountDevices.where((d) {
    final id = DeviceIdentity.normalizeDeviceId(d.deviceId);
    return id.isNotEmpty && id != localId && !hidden.contains(id);
  }).toList();
}

class _SidebarBrand extends StatelessWidget {
  const _SidebarBrand();

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(6, 0, 6, 4),
      child: Row(
        children: [
          const Image(
            image: AssetImage('assets/images/osmium_logo.png'),
            width: 18,
            height: 18,
          ),
          const SizedBox(width: 8),
          Text(
            'Osmium',
            style: MacosTheme.of(context).typography.headline
                .copyWith(fontWeight: FontWeight.w600),
          ),
        ],
      ),
    );
  }
}

class _SidebarList extends ConsumerWidget {
  const _SidebarList({
    required this.scrollController,
    required this.peers,
    required this.destination,
    required this.onSelect,
  });

  final ScrollController scrollController;
  final List<AccountDeviceDto> peers;
  final ShellDestination destination;
  final ValueChanged<ShellDestination> onSelect;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final online = ref.watch(
      appControllerProvider.select(
        (c) => c.signalingState == SignalingConnectionState.connected,
      ),
    );
    final localName = ref.watch(
      appControllerProvider.select((app) => app.identity.deviceName),
    );
    return ListView(
      controller: scrollController,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      children: [
        const _SidebarHeader('本机设备'),
        SidebarTile(
          icon: CupertinoIcons.desktopcomputer,
          label: localName,
          selected: destination == ShellDestination.localDevice,
          onTap: () => onSelect(ShellDestination.localDevice),
        ),
        if (peers.isNotEmpty) ...[
          for (final p in peers)
            SidebarTile(
              icon: CupertinoIcons.desktopcomputer,
              label: p.isBeingControlled ? '● ${p.displayName}' : p.displayName,
              tooltip: '${p.displayName} - ${p.isOnline ? '在线' : '离线'}',
              dimmed: !p.isOnline,
              selected: destination == ShellDestination.peer(p.deviceId),
              onTap: () => onSelect(ShellDestination.peer(p.deviceId)),
            ),
          const SizedBox(height: 10),
        ],
        const _SidebarHeader('远程协助'),
        SidebarTile(
          icon: CupertinoIcons.bolt_horizontal_circle,
          label: '开始协助',
          selected: destination == ShellDestination.connect,
          onTap: () => onSelect(ShellDestination.connect),
          trailing: online
              ? null
              : MacosIcon(
                  CupertinoIcons.wifi_slash,
                  size: 13,
                  color: OsmiumMacTheme.tertiaryText(context),
                ),
        ),
        SidebarTile(
          icon: CupertinoIcons.square_grid_2x2,
          label: '快速启动',
          selected: destination == ShellDestination.quickLaunch,
          onTap: () => onSelect(ShellDestination.quickLaunch),
        ),
        SidebarTile(
          icon: CupertinoIcons.game_controller,
          label: '手柄映射',
          selected: destination == ShellDestination.gamepad,
          onTap: () => onSelect(ShellDestination.gamepad),
        ),
      ],
    );
  }
}

class _SidebarFooter extends ConsumerWidget {
  const _SidebarFooter({required this.destination, required this.onSelect});

  final ShellDestination destination;
  final ValueChanged<ShellDestination> onSelect;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final account = ref.watch(appControllerProvider.select((c) => c.account));
    final loggedIn = ref.watch(
      appControllerProvider.select((c) => c.isLoggedIn),
    );
    final label = loggedIn && account != null && account.username.isNotEmpty
        ? account.username
        : '账户管理';
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        SidebarTile(
          icon: CupertinoIcons.person_crop_circle,
          label: label,
          selected: destination == ShellDestination.account,
          onTap: () => onSelect(ShellDestination.account),
        ),
        SidebarTile(
          icon: CupertinoIcons.gear,
          label: '设置',
          selected: destination.section == ShellSection.settings,
          onTap: () => onSelect(ShellDestination.settings),
        ),
      ],
    );
  }
}

class _SidebarHeader extends StatelessWidget {
  const _SidebarHeader(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 8, 8, 4),
      child: Text(
        text,
        style: MacosTheme.of(context).typography.subheadline.copyWith(
          fontWeight: FontWeight.w600,
          color: OsmiumMacTheme.tertiaryText(context),
        ),
      ),
    );
  }
}

/// Sidebar row with the native source-list look: accent capsule when
/// selected, faint hover, optional dimming for offline devices.
class SidebarTile extends StatefulWidget {
  const SidebarTile({
    super.key,
    required this.icon,
    required this.label,
    required this.selected,
    required this.onTap,
    this.tooltip,
    this.trailing,
    this.dimmed = false,
  });

  final IconData icon;
  final String label;
  final bool selected;
  final VoidCallback onTap;
  final String? tooltip;
  final Widget? trailing;
  final bool dimmed;

  @override
  State<SidebarTile> createState() => _SidebarTileState();
}

class _SidebarTileState extends State<SidebarTile> {
  bool _hover = false;
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final theme = MacosTheme.of(context);
    final isDark = OsmiumMacTheme.isDark(context);
    final selectedFill = isDark
        ? const Color(0x24FFFFFF)
        : const Color(0x14000000);
    final hoverFill = isDark
        ? const Color(0x0FFFFFFF)
        : const Color(0x0A000000);
    final fg = theme.typography.body.color;

    Widget tile = MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 120),
          height: 32,
          margin: const EdgeInsets.symmetric(vertical: 1),
          padding: const EdgeInsets.symmetric(horizontal: 8),
          decoration: BoxDecoration(
            color: widget.selected
                ? selectedFill
                : ((_hover || _focused) ? hoverFill : const Color(0x00000000)),
            borderRadius: BorderRadius.circular(9),
          ),
          child: Opacity(
            opacity: widget.dimmed ? 0.55 : 1,
            child: Row(
              children: [
                GlassIconTile(
                  icon: widget.icon,
                  color: widget.selected
                      ? GlassTheme.of(context).accent
                      : const Color(0xFF727D8A),
                  size: 22,
                ),
                const SizedBox(width: 9),
                Expanded(
                  child: Text(
                    widget.label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.typography.body.copyWith(
                      color: fg,
                      fontWeight: widget.selected
                          ? FontWeight.w600
                          : FontWeight.w400,
                    ),
                  ),
                ),
                ?widget.trailing,
              ],
            ),
          ),
        ),
      ),
    );
    if (widget.tooltip != null) {
      tile = MacosTooltip(message: widget.tooltip!, child: tile);
    }
    return Semantics(
      button: true,
      selected: widget.selected,
      child: FocusableActionDetector(
        onShowFocusHighlight: (show) => setState(() => _focused = show),
        actions: {
          ActivateIntent: CallbackAction<ActivateIntent>(
            onInvoke: (_) {
              widget.onTap();
              return null;
            },
          ),
        },
        child: tile,
      ),
    );
  }
}
