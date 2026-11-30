import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:macos_ui/macos_ui.dart';

import '../../core/models/account_models.dart';
import '../../core/models/device_identity.dart';
import '../../services/session/remote_session_controller.dart';
import '../../state/app_controller.dart';
import '../shell/shell_scope.dart';
import '../widgets/osmium_card.dart';
import '../widgets/osmium_dialogs.dart';
import '../widgets/osmium_page.dart';

class QuickLaunchPage extends ConsumerStatefulWidget {
  const QuickLaunchPage({super.key});

  @override
  ConsumerState<QuickLaunchPage> createState() => _QuickLaunchPageState();
}

class _QuickLaunchPageState extends ConsumerState<QuickLaunchPage> {
  String _deviceId = '';
  String? _launching;
  ValueNotifier<bool>? _cancel;

  @override
  void dispose() {
    _cancel?.value = true;
    super.dispose();
  }

  Future<void> _launch(AppController app, QuickLaunchAppDto entry) async {
    final scope = ShellScope.of(context);
    final cancel = _cancel = ValueNotifier(false);
    setState(() => _launching = '正在启动 ${entry.name}…');
    try {
      final result = await app.launchQuickApp(
        entry,
        cancelled: cancel,
        onStage: (stage) {
          if (mounted) setState(() => _launching = stage);
        },
      );
      if (!mounted || result.cancelled || cancel.value) return;
      if (result.ok) {
        await scope.openSession(
          SessionConnectRequest(
            targetDeviceId: entry.deviceId,
            targetDeviceName: result.deviceName,
            sameAccount: true,
          ),
        );
      } else {
        OsmiumToast.show(context, result.message);
      }
    } finally {
      _cancel = null;
      cancel.dispose();
      if (mounted) setState(() => _launching = null);
    }
  }

  Future<void> _add(AppController app) async {
    final hosts = app.accountDevices
        .where(
          (d) =>
              d.deviceId != app.identity.deviceId &&
              d.isOnline &&
              d.allowQuickLaunch,
        )
        .toList();
    if (hosts.isEmpty) {
      await showOsmiumAlert(
        context,
        title: '没有可用的主机',
        message: '请在在线的 Windows 主机上启用快速启动。',
      );
      return;
    }
    final added = await showMacosSheet<bool>(
      context: context,
      builder: (_) => _AddAppSheet(app: app, hosts: hosts),
    );
    if (added == true) await app.refreshQuickLaunchApps();
  }

  @override
  Widget build(BuildContext context) {
    final app = ref.watch(appControllerProvider);
    final devices = {
      '': '全部设备',
      for (final a in app.quickLaunchApps) a.deviceId: a.deviceName,
    };
    final visible = app.quickLaunchApps.where(
      (a) =>
          !devices.containsKey(_deviceId) ||
          _deviceId.isEmpty ||
          a.deviceId == _deviceId,
    );
    return OsmiumPage(
      title: '快速启动',
      children: [
        if (!app.isLoggedIn)
          EmptyState(
            icon: CupertinoIcons.square_grid_2x2,
            title: '登录后使用快速启动',
            action: OsmiumButton(
              controlSize: ControlSize.large,
              child: const Text('登录'),
              onPressed: () =>
                  ShellScope.of(context).navigate(ShellDestination.account),
            ),
          )
        else ...[
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              MacosPopupButton<String>(
                value: devices.containsKey(_deviceId) ? _deviceId : '',
                items: [
                  for (final e in devices.entries)
                    MacosPopupMenuItem(value: e.key, child: Text(e.value)),
                ],
                onChanged: (v) => setState(() => _deviceId = v ?? ''),
              ),
              const SizedBox(width: 8),
              OsmiumButton(
                controlSize: ControlSize.regular,
                secondary: true,
                onPressed: app.refreshingQuickLaunch
                    ? null
                    : app.refreshQuickLaunchApps,
                child: const Text('刷新'),
              ),
              const SizedBox(width: 8),
              OsmiumButton(
                controlSize: ControlSize.regular,
                onPressed: _launching != null ? null : () => _add(app),
                child: const Text('添加程序'),
              ),
            ],
          ),
          if (_launching != null)
            SettingsRow(
              title: _launching!,
              trailing: OsmiumButton(
                controlSize: ControlSize.regular,
                secondary: true,
                onPressed: () => _cancel?.value = true,
                child: const Text('取消'),
              ),
            ),
          if (app.refreshingQuickLaunch && app.quickLaunchApps.isEmpty)
            const Center(child: ProgressCircle())
          else if (visible.isEmpty)
            const EmptyState(
              icon: CupertinoIcons.square_grid_2x2,
              title: '暂无程序',
            )
          else
            Wrap(
              spacing: 12,
              runSpacing: 12,
              children: [
                for (final entry in visible)
                  SizedBox(
                    width: 250,
                    child: OsmiumCard(
                      onTap: _launching == null
                          ? () => _launch(app, entry)
                          : null,
                      child: Row(
                        children: [
                          _AppIcon(entry.iconData),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  entry.name,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                                Text(
                                  entry.deviceName,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: MacosTheme.of(context)
                                      .typography
                                      .caption1,
                                ),
                              ],
                            ),
                          ),
                          MacosPulldownButton(
                            icon: CupertinoIcons.ellipsis,
                            items: [
                              MacosPulldownMenuItem(
                                title: const Text('启动并连接'),
                                enabled: _launching == null,
                                onTap: () => _launch(app, entry),
                              ),
                              MacosPulldownMenuItem(
                                title: const Text('移除'),
                                onTap: () async {
                                  if (!await showOsmiumConfirm(
                                    context,
                                    title: '移除「${entry.name}」？',
                                    confirmLabel: '移除',
                                    destructive: true,
                                  )) {
                                    return;
                                  }
                                  final result = await app.accountService
                                      .deleteQuickLaunchApp(entry.id);
                                  if (result.ok) {
                                    await app.refreshQuickLaunchApps();
                                  } else if (context.mounted) {
                                    OsmiumToast.show(
                                      context,
                                      result.message.isEmpty
                                          ? '移除失败'
                                          : result.message,
                                    );
                                  }
                                },
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
              ],
            ),
        ],
      ],
    );
  }
}

class _AppIcon extends StatelessWidget {
  const _AppIcon(this.data);
  final String? data;

  @override
  Widget build(BuildContext context) {
    const fallback = MacosIcon(CupertinoIcons.app, size: 32);
    if (data == null || data!.length > 300000) return fallback;
    try {
      final uri = Uri.tryParse(data!)?.data;
      if (uri == null || !uri.mimeType.startsWith('image/')) return fallback;
      return Image.memory(
        uri.contentAsBytes(),
        width: 32,
        height: 32,
        errorBuilder: (_, _, _) => fallback,
      );
    } on FormatException {
      return fallback;
    }
  }
}

class _AddAppSheet extends StatefulWidget {
  const _AddAppSheet({required this.app, required this.hosts});
  final AppController app;
  final List<AccountDeviceDto> hosts;

  @override
  State<_AddAppSheet> createState() => _AddAppSheetState();
}

class _AddAppSheetState extends State<_AddAppSheet> {
  late String _host = widget.hosts.first.deviceId;
  final _path = TextEditingController();
  final _name = TextEditingController();
  QuickLaunchBrowseResult? _listing;
  QuickLaunchValidateResult? _selection;
  bool _busy = false;
  int _step = 0;
  String? _error;

  @override
  void dispose() {
    _path.dispose();
    _name.dispose();
    super.dispose();
  }

  Future<T> _ask<T>(
    Stream<T> stream,
    bool Function(String) send,
    bool Function(T, String) matches,
  ) async {
    final id = DeviceIdentity.generateDeviceSecret();
    final response = Completer<T>();
    final sub = stream.listen((value) {
      if (!response.isCompleted && matches(value, id)) response.complete(value);
    });
    try {
      if (!send(id)) throw StateError('信令服务未连接');
      return await response.future.timeout(const Duration(seconds: 12));
    } finally {
      await sub.cancel();
    }
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await action();
    } on TimeoutException {
      if (mounted) _error = '主机响应超时';
    } on StateError catch (e) {
      if (mounted) _error = e.message;
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _browse(String path) => _run(() async {
    final sig = widget.app.signaling;
    final result = await _ask(
      sig.quickLaunchBrowseResponseStream,
      (id) => sig.sendQuickLaunchBrowseRequest(
        requestId: id,
        targetDeviceId: _host,
        path: path,
      ),
      (res, id) =>
          res.requestId == id &&
          DeviceIdentity.normalizeDeviceId(res.hostDeviceId) == _host,
    );
    if (!mounted) return;
    if (!result.ok) {
      throw StateError(result.reason.isEmpty ? '无法浏览此目录' : result.reason);
    }
    _path.text = result.currentPath;
    _listing = result;
    _step = 1;
  });

  Future<void> _validate(String path) => _run(() async {
    final sig = widget.app.signaling;
    final result = await _ask(
      sig.quickLaunchValidateResponseStream,
      (id) => sig.sendQuickLaunchValidateRequest(
        requestId: id,
        targetDeviceId: _host,
        path: path,
      ),
      (res, id) =>
          res.requestId == id &&
          DeviceIdentity.normalizeDeviceId(res.hostDeviceId) == _host,
    );
    if (!mounted) return;
    if (!result.ok && !result.needsExeSelection) {
      throw StateError(result.reason.isEmpty ? '无法使用此程序' : result.reason);
    }
    if (result.needsExeSelection) {
      _listing = QuickLaunchBrowseResult(
        currentPath: result.directoryPath,
        executables: result.candidates,
      );
    } else if (result.resolvedExePath.isNotEmpty) {
      _selection = result;
      _name.text = result.suggestedName;
      _step = 2;
    }
  });

  Future<void> _add() => _run(() async {
    final name = _name.text.trim();
    if (name.isEmpty) throw StateError('请输入程序名称');
    final result = await widget.app.accountService.addQuickLaunchApp(
      deviceId: _host,
      name: name,
      exePath: _selection!.resolvedExePath,
      iconData: _selection!.iconData,
    );
    if (!mounted) return;
    if (result.ok) {
      Navigator.of(context).pop(true);
    } else {
      throw StateError(result.message.isEmpty ? '添加失败' : result.message);
    }
  });

  Widget _button(String name, VoidCallback? action, {bool secondary = false}) =>
      OsmiumButton(
        controlSize: ControlSize.regular,
        secondary: secondary,
        onPressed: _busy ? null : action,
        child: Text(name),
      );

  @override
  Widget build(BuildContext context) => OsmiumSheet(
    title: ['选择主机', '选择程序', '确认添加'][_step],
    actions: [
      if (_busy) const ProgressCircle(),
      _button('取消', () => Navigator.of(context).pop(), secondary: true),
      if (_step > 0)
        _button(
          '上一步',
          () => setState(() {
            _step--;
            _error = null;
          }),
          secondary: true,
        ),
      if (_step == 0) _button('继续', () => _browse('')),
      if (_step == 2) _button('添加', _add),
    ],
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_step == 0)
          PopupRow(
            title: '主机',
            value: _host,
            options: {
              for (final host in widget.hosts) host.deviceId: host.displayName,
            },
            onChanged: (v) => setState(() => _host = v),
          ),
        if (_step == 1) ...[
          Row(
            children: [
              _button('磁盘', () => _browse(''), secondary: true),
              const SizedBox(width: 8),
              _button(
                '上级',
                _listing?.parentPath.isNotEmpty == true
                    ? () => _browse(_listing!.parentPath)
                    : null,
                secondary: true,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: MacosTextField(
                  controller: _path,
                  placeholder: '路径',
                  onSubmitted: (v) => v.toLowerCase().endsWith('.exe')
                      ? _validate(v)
                      : _browse(v),
                ),
              ),
              const SizedBox(width: 8),
              _button(
                '打开',
                () => _path.text.toLowerCase().endsWith('.exe')
                    ? _validate(_path.text)
                    : _browse(_path.text),
              ),
            ],
          ),
          const SizedBox(height: 8),
          for (final d
              in _listing?.directories ?? const <QuickLaunchBrowseEntry>[])
            SettingsRow(
              title: d.name,
              icon: CupertinoIcons.folder,
              onTap: _busy ? null : () => _browse(d.path),
            ),
          for (final f
              in _listing?.executables ?? const <QuickLaunchBrowseEntry>[])
            SettingsRow(
              title: f.name,
              icon: CupertinoIcons.app,
              onTap: _busy ? null : () => _validate(f.path),
            ),
        ],
        if (_step == 2) ...[
          Text(_selection!.resolvedExePath),
          const SizedBox(height: 8),
          MacosTextField(
            controller: _name,
            placeholder: '程序名称',
            maxLength: 64,
            onSubmitted: (_) => _add(),
          ),
        ],
        if (_error != null)
          Padding(padding: const EdgeInsets.only(top: 8), child: Text(_error!)),
      ],
    ),
  );
}
