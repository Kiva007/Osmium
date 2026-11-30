import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:macos_ui/macos_ui.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../../core/models/account_models.dart';
import '../../core/models/device_identity.dart';
import '../../state/app_controller.dart';
import '../session/captcha_webview_page.dart';
import '../shell/shell_scope.dart';
import '../theme/osmium_mac_theme.dart';
import '../widgets/osmium_card.dart';
import '../widgets/osmium_dialogs.dart';
import '../widgets/osmium_page.dart';
import 'auth/account_auth_view.dart';

class AccountPage extends ConsumerStatefulWidget {
  const AccountPage({super.key});

  @override
  ConsumerState<AccountPage> createState() => _AccountPageState();
}

class _AccountPageState extends ConsumerState<AccountPage> {
  final _tabs = MacosTabController(length: 4);
  Future<AccountApiResult<Map<String, dynamic>>>? _history;
  bool _busy = false;

  static const _titles = ['资料', '设备', '登录记录', '远程记录'];

  @override
  void initState() {
    super.initState();
    _tabs.addListener(_refreshHistory);
  }

  void _refreshHistory() {
    if (_tabs.index < 2) return;
    final service = ref.read(accountServiceProvider);
    setState(
      () => _history = service.fetchAccountHistory(remote: _tabs.index == 3),
    );
  }

  @override
  void dispose() {
    _tabs.dispose();
    super.dispose();
  }

  Widget _button(String label, VoidCallback? action) => OsmiumButton(
    controlSize: ControlSize.regular,
    secondary: true,
    onPressed: _busy ? null : action,
    child: Text(label),
  );

  Future<void> _run(Future<void> Function() action) async {
    if (!mounted || _busy) return;
    setState(() => _busy = true);
    try {
      await action();
    } on FormatException catch (e) {
      if (mounted) OsmiumToast.show(context, e.message);
    } catch (_) {
      if (mounted) OsmiumToast.show(context, '操作失败，请重试');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<bool> _verify(
    AppController app,
    AccountApiResult<dynamic> result,
  ) async {
    if (!mounted) return false;
    if (result.needsCaptcha) {
      final verified = await Navigator.of(context).push<Map<String, dynamic>>(
        CupertinoPageRoute(
          builder: (_) => CaptchaWebViewPage(
            challenge: result.challenge!,
            accountService: app.accountService,
          ),
        ),
      );
      return verified != null && mounted;
    }
    if (!result.ok) {
      throw FormatException(
        result.httpStatusCode == 0
            ? '无法连接账户服务'
            : result.message.isEmpty
            ? '操作失败'
            : result.message,
      );
    }
    return true;
  }

  Future<void> _avatar(AppController app) => _run(() async {
    final bridge = ref.read(platformBridgeProvider);
    final picked = await FilePicker.platform.pickFiles(type: FileType.image);
    final path = picked?.files.single.path;
    if (path == null || !mounted) return;
    final file = File(path);
    if (await file.length() > 20 * 1024 * 1024) {
      throw const FormatException('图片不得超过 20 MB');
    }
    final avatar = await bridge.compressAvatar(await file.readAsBytes());
    if (!mounted) return;
    if (avatar == null) throw const FormatException('无法读取图片');
    await _verify(app, await app.updateAccountProfile(avatarData: avatar));
  });

  Future<void> _twoFa(AppController app, AccountSessionData account) =>
      _run(() async {
        final password = await showOsmiumTextInput(
          context,
          title: '确认账户密码',
          obscure: true,
          trim: false,
        );
        if (password == null || password.isEmpty || !mounted) return;
        final service = app.accountService;
        if (account.twoFaEnabled) {
          if (!await showOsmiumConfirm(
                context,
                title: '关闭两步验证？',
                destructive: true,
              ) ||
              !mounted) {
            return;
          }
          if (await _verify(app, await service.removeTwoFa(password))) {
            await app.refreshAccountProfile();
          }
          return;
        }
        final result = await service.startTwoFaSetup(password);
        if (!await _verify(app, result) || !mounted) return;
        final data = result.data;
        final token = data?['setup_token'];
        final secret = data?['secret'];
        final uri = data?['otpauth_uri'];
        if (token is! String || secret is! String || uri is! String) {
          throw const FormatException('无法获取两步验证密钥');
        }
        await showMacosSheet<void>(
          context: context,
          builder: (ctx) => OsmiumSheet(
            title: '设置两步验证',
            width: 400,
            actions: [
              OsmiumButton(
                controlSize: ControlSize.large,
                onPressed: () => Navigator.of(ctx).pop(),
                child: const Text('继续'),
              ),
            ],
            child: Column(
              spacing: 12,
              children: [
                ColoredBox(
                  color: const Color(0xFFFFFFFF),
                  child: QrImageView(data: uri, size: 200),
                ),
                OsmiumButton(
                  controlSize: ControlSize.regular,
                  secondary: true,
                  child: const Text('复制设定密钥'),
                  onPressed: () =>
                      Clipboard.setData(ClipboardData(text: secret)),
                ),
              ],
            ),
          ),
        );
        if (!mounted) return;
        final code = await showOsmiumTextInput(
          context,
          title: '输入验证器中显示的验证码',
          maxLength: 6,
        );
        if (code != null &&
            code.isNotEmpty &&
            mounted &&
            await _verify(app, await service.finishTwoFaSetup(token, code))) {
          await app.refreshAccountProfile();
        }
      });

  Future<void> _email(
    AppController app,
    AccountSessionData account, {
    bool recovery = false,
  }) => _run(() async {
    final address = await showOsmiumTextInput(
      context,
      title: recovery ? '设置恢复邮箱' : '设置邮箱',
      placeholder: '邮箱',
    );
    if (!mounted || address == null) return;
    if (!address.contains('@')) throw const FormatException('请输入有效的邮箱');
    String? password;
    if (account.hasPassword) {
      password = await showOsmiumTextInput(
        context,
        title: '确认账户密码',
        obscure: true,
        trim: false,
      );
      if (!mounted || password == null || password.isEmpty) return;
    }
    final sent = recovery
        ? await app.startBindRecoveryEmailSendCode(
            password: password ?? '',
            currentEmail: account.email,
            recoveryEmail: address,
          )
        : await app.startChangeEmailSendCode(
            password: password,
            currentEmail: account.email,
            newEmail: address,
          );
    if (!await _verify(app, sent) || !mounted) return;
    final code = await showOsmiumTextInput(
      context,
      title: '邮箱验证码',
      placeholder: address,
    );
    if (!mounted || code == null || code.isEmpty) return;
    final result = recovery
        ? await app.confirmBindRecoveryEmail(
            password: password ?? '',
            recoveryEmail: address,
            code: code,
          )
        : await app.confirmChangeEmail(
            password: password,
            newEmail: address,
            code: code,
          );
    if (await _verify(app, result)) await app.refreshAccountProfile();
  });

  Future<void> _removeRecovery(AppController app, AccountSessionData account) =>
      _run(() async {
        if (!await showOsmiumConfirm(
              context,
              title: '移除恢复邮箱？',
              destructive: true,
            ) ||
            !mounted) {
          return;
        }
        final password = await showOsmiumTextInput(
          context,
          title: '确认账户密码',
          obscure: true,
          trim: false,
        );
        if (!mounted || password == null || password.isEmpty) return;
        final sent = await app.startRemoveRecoveryEmailSendCode(
          password: password,
          confirmEmail: account.recoveryEmail,
        );
        if (!await _verify(app, sent) || !mounted) return;
        final code = await showOsmiumTextInput(context, title: '恢复邮箱验证码');
        if (mounted && code != null && code.isNotEmpty) {
          await _verify(
            app,
            await app.confirmRemoveRecoveryEmail(
              password: password,
              code: code,
            ),
          );
        }
      });

  Future<void> _lock(AppController app, AccountSessionData account) =>
      _run(() async {
        final unlock = account.locked;
        final action = unlock ? '解锁' : '锁定';
        if (!await showOsmiumConfirm(
              context,
              title: '$action账户？',
              confirmLabel: action,
              destructive: !unlock,
            ) ||
            !mounted) {
          return;
        }
        final service = app.accountService;
        if (!await _verify(
              app,
              await service.sendAccountLockCode(account.email, unlock: unlock),
            ) ||
            !mounted) {
          return;
        }
        final code = await showOsmiumTextInput(
          context,
          title: '邮箱验证码',
          placeholder: account.email,
        );
        if (mounted &&
            code != null &&
            code.isNotEmpty &&
            await _verify(
              app,
              await service.confirmAccountLock(code, unlock: unlock),
            )) {
          await app.refreshAccountProfile();
        }
      });

  Future<void> _blacklist(AppController app) => _run(() async {
    while (mounted) {
      final service = app.accountService;
      final result = await service.fetchBlacklist();
      if (!await _verify(app, result) || !mounted) return;
      final raw = result.data?['items'];
      final items = raw is List
          ? raw.whereType<Map<String, dynamic>>()
          : const <Map<String, dynamic>>[];
      final id = await showMacosSheet<String>(
        context: context,
        builder: (ctx) => OsmiumSheet(
          title: '黑名单',
          actions: [
            OsmiumButton(
              controlSize: ControlSize.regular,
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('关闭'),
            ),
          ],
          child: Column(
            children: [
              if (items.isEmpty) const Text('黑名单为空'),
              for (final item in items)
                SettingsRow(
                  title:
                      '${item['blocked_username'] ?? item['blocked_user_id'] ?? '—'}',
                  trailing: OsmiumButton(
                    controlSize: ControlSize.regular,
                    secondary: true,
                    onPressed: item['blocked_user_id'] is String
                        ? () => Navigator.of(ctx).pop(item['blocked_user_id'])
                        : null,
                    child: const Text('移除'),
                  ),
                ),
            ],
          ),
        ),
      );
      if (id == null || id.isEmpty || !mounted) return;
      if (await showOsmiumConfirm(context, title: '从黑名单中移除？') && mounted) {
        await _verify(app, await service.removeBlacklistUser(id));
      }
    }
  });

  Future<void> _manageBinding(
    AppController app,
    String provider,
    String label,
    bool bound,
  ) => _run(() async {
    if (bound) {
      if (await showOsmiumConfirm(context, title: '解除 $label 绑定？') && mounted) {
        await _verify(app, await app.unbindOAuthProvider(provider));
      }
      return;
    }
    final bridge = ref.read(platformBridgeProvider);
    final started = await app.startOAuthBind(provider);
    if (!await _verify(app, started) || !mounted) return;
    final data = started.data;
    if (data == null) throw const FormatException('无法发起绑定');
    final service = app.accountService;
    var completed = false;
    try {
      if (!await bridge.openExternalUrl(data.authorizeUrl)) {
        throw const FormatException('无法打开浏览器');
      }
      final deadline = DateTime.now().add(
        Duration(seconds: data.expiresIn.clamp(15, 600)),
      );
      while (mounted && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(
          Duration(milliseconds: data.pollIntervalMs.clamp(1000, 5000)),
        );
        if (!mounted) return;
        final result = await service.pollOAuthStatus(
          pollUrl: data.pollUrl,
          pollSecret: data.pollSecret,
        );
        if (!mounted) return;
        if (result.ok && result.data?.state == 'completed') {
          completed = true;
          await app.refreshOAuthBindings();
          return;
        }
        if (result.isPending ||
            result.httpStatusCode == 0 ||
            result.data?.state == 'pending') {
          continue;
        }
        throw FormatException(
          result.message.isEmpty ? '绑定未完成' : result.message,
        );
      }
      if (mounted) throw const FormatException('授权已过期');
    } finally {
      if (!completed) {
        unawaited(
          service.cancelOAuthLogin(
            state: data.state,
            pollSecret: data.pollSecret,
          ),
        );
      }
    }
  });

  Future<void> _setPassword(AppController app, AccountSessionData account) =>
      _run(() async {
        if (!await _verify(
              app,
              await app.startSetPasswordSendCode(confirmEmail: account.email),
            ) ||
            !mounted) {
          return;
        }
        final code = await showOsmiumTextInput(context, title: '邮箱验证码');
        if (code == null || code.isEmpty || !mounted) return;
        final password = await showOsmiumTextInput(
          context,
          title: '设置密码',
          obscure: true,
          trim: false,
        );
        if (password == null || password.isEmpty || !mounted) return;
        final confirm = await showOsmiumTextInput(
          context,
          title: '确认密码',
          obscure: true,
          trim: false,
        );
        if (confirm == null || !mounted) return;
        if (password != confirm) throw const FormatException('两次密码输入不一致');
        if (await _verify(
          app,
          await app.confirmSetPassword(code: code, newPassword: password),
        )) {
          await app.refreshAccountProfile();
        }
      });

  Future<void> _keys(
    AppController app,
    AccountSessionData account,
  ) => _run(() async {
    final service = app.accountService;
    while (mounted) {
      final result = await service.fetchLoginKeys();
      if (!await _verify(app, result) || !mounted) return;
      final action = await showMacosSheet<String>(
        context: context,
        builder: (ctx) => OsmiumSheet(
          title: '登录密钥',
          actions: [
            OsmiumButton(
              controlSize: ControlSize.regular,
              secondary: true,
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('关闭'),
            ),
            OsmiumButton(
              controlSize: ControlSize.regular,
              onPressed: account.hasEmail
                  ? () => Navigator.of(ctx).pop('')
                  : null,
              child: const Text('新建'),
            ),
          ],
          child: Column(
            children: [
              if (result.data?.keys.isEmpty != false) const Text('暂无登录密钥'),
              for (final key in result.data?.keys ?? const <LoginKeyItemDto>[])
                SettingsRow(
                  title: key.name,
                  caption: key.keyPrefix,
                  trailing: OsmiumButton(
                    controlSize: ControlSize.regular,
                    secondary: true,
                    onPressed: () => Navigator.of(ctx).pop(key.id),
                    child: const Text('撤销'),
                  ),
                ),
            ],
          ),
        ),
      );
      if (action == null || !mounted) return;
      if (action.isNotEmpty) {
        if (await showOsmiumConfirm(
          context,
          title: '撤销登录密钥？',
          destructive: true,
        )) {
          await _verify(app, await service.deleteLoginKey(action));
        }
        continue;
      }
      final name = await showOsmiumTextInput(
        context,
        title: '新建登录密钥',
        placeholder: '名称',
      );
      if (name == null || !mounted) continue;
      if (!await _verify(
            app,
            await service.startCreateLoginKeySendCode(
              confirmEmail: account.email,
            ),
          ) ||
          !mounted) {
        continue;
      }
      final code = await showOsmiumTextInput(context, title: '邮箱验证码');
      if (code == null || code.isEmpty || !mounted) continue;
      final key = await service.createLoginKey(code: code, name: name);
      if (!await _verify(app, key) || !mounted || key.data == null) continue;
      await showMacosSheet<void>(
        context: context,
        builder: (ctx) => OsmiumSheet(
          title: '保存登录密钥',
          actions: [
            OsmiumButton(
              controlSize: ControlSize.regular,
              onPressed: () async {
                await Clipboard.setData(
                  ClipboardData(text: key.data!.loginKey),
                );
                if (ctx.mounted) Navigator.of(ctx).pop();
              },
              child: const Text('复制并关闭'),
            ),
          ],
          child: Text(key.data!.loginKey),
        ),
      );
    }
  });

  @override
  Widget build(BuildContext context) {
    final app = ref.watch(appControllerProvider);
    final account = app.account;
    if (!app.isLoggedIn || account == null) {
      return const OsmiumPage(title: '账户管理', body: AccountAuthView());
    }
    return ListenableBuilder(
      listenable: _tabs,
      builder: (context, _) => OsmiumPage(
        title: '账户管理',
        children: [
          Align(
            alignment: Alignment.centerLeft,
            child: MacosSegmentedControl(
              controller: _tabs,
              tabs: [for (final label in _titles) MacosTab(label: label)],
            ),
          ),
          switch (_tabs.index) {
            0 => _profile(app, account),
            1 => _devices(app),
            _ => _historyView(),
          },
        ],
      ),
    );
  }

  Widget _profile(AppController app, AccountSessionData account) {
    final avatar = Uri.tryParse(account.avatarData ?? '')?.data;
    const avatarIcon = MacosIcon(CupertinoIcons.person_crop_circle, size: 32);
    return SettingsGroup(
      children: [
        if (!account.isProfileComplete)
          const SettingsRow(
            title: '请绑定邮箱并设置密码',
            icon: CupertinoIcons.info_circle,
          ),
        SettingsRow(
          title: account.username.isEmpty ? '用户名' : account.username,
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            spacing: 8,
            children: [
              if (avatar != null && (account.avatarData?.length ?? 0) < 96000)
                ClipOval(
                  child: Image.memory(
                    avatar.contentAsBytes(),
                    width: 32,
                    height: 32,
                    fit: BoxFit.cover,
                    errorBuilder: (_, _, _) => avatarIcon,
                  ),
                )
              else
                avatarIcon,
              _button('更换头像', () => _avatar(app)),
              _button(
                '编辑名称',
                () => _run(() async {
                  final name = await showOsmiumTextInput(
                    context,
                    title: '用户名',
                    initial: account.username,
                    maxLength: 32,
                  );
                  if (name != null && name.isNotEmpty && mounted) {
                    await _verify(
                      app,
                      await app.updateAccountProfile(username: name),
                    );
                  }
                }),
              ),
            ],
          ),
        ),
        SettingsRow(
          title: '邮箱',
          caption: account.hasEmail ? account.email : null,
          trailing: _button(
            account.hasEmail ? '更换' : '绑定',
            () => _email(app, account),
          ),
        ),
        if (account.hasPassword && account.hasEmail)
          SettingsRow(
            title: '恢复邮箱',
            caption: account.hasRecoveryEmail ? account.recoveryEmail : null,
            trailing: _button(
              account.hasRecoveryEmail ? '更换' : '绑定',
              () => _email(app, account, recovery: true),
            ),
          ),
        if (account.hasRecoveryEmail && account.hasPassword)
          SettingsRow(
            title: '移除恢复邮箱',
            trailing: _button('移除', () => _removeRecovery(app, account)),
          ),
        if (app.oauthBindings case final bindings?)
          for (final (provider, label) in [
            ('google', 'Google'),
            ('qq', 'QQ'),
            ('wechat', '微信'),
          ])
            if (bindings.isVisible(provider))
              SettingsRow(
                title: label,
                trailing: _button(
                  bindings.isBound(provider) ? '解除绑定' : '绑定',
                  () => _manageBinding(
                    app,
                    provider,
                    label,
                    bindings.isBound(provider),
                  ),
                ),
              ),
        SettingsRow(
          title: '账户锁定',
          trailing: _button(
            account.locked ? '解锁' : '锁定',
            account.hasEmail ? () => _lock(app, account) : null,
          ),
        ),
        SettingsRow(
          title: '黑名单',
          trailing: _button('管理', () => _blacklist(app)),
        ),
        if (account.hasEmail && !account.hasPassword)
          SettingsRow(
            title: '密码',
            trailing: _button('设置', () => _setPassword(app, account)),
          ),
        SettingsRow(
          title: '两步验证',
          trailing: _button(
            account.twoFaEnabled ? '关闭' : '设置',
            account.hasPassword ? () => _twoFa(app, account) : null,
          ),
        ),
        SettingsRow(
          title: '登录密钥',
          trailing: _button('管理', () => _keys(app, account)),
        ),
        SettingsRow(
          title: '账户',
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            spacing: 8,
            children: [
              _button(
                '退出登录',
                () => _run(() async {
                  if (await showOsmiumConfirm(context, title: '退出当前账户？')) {
                    await app.logout();
                  }
                }),
              ),
              if (account.hasPassword)
                _button(
                  '删除账户',
                  () => _run(() async {
                    if (!await showOsmiumConfirm(
                          context,
                          title: '永久删除账户？',
                          message: '此操作无法撤销。',
                          confirmLabel: '删除账户',
                          destructive: true,
                        ) ||
                        !mounted) {
                      return;
                    }
                    final password = await showOsmiumTextInput(
                      context,
                      title: '确认账户密码',
                      obscure: true,
                      trim: false,
                    );
                    if (password != null && password.isNotEmpty && mounted) {
                      await _verify(
                        app,
                        await app.accountService.deleteAccount(password),
                      );
                    }
                  }),
                ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _devices(AppController app) => SettingsGroup(
    children: [
      SettingsRow(
        title: '${app.accountDevices.length} 台设备',
        trailing: _button(
          '刷新',
          app.refreshingDevices ? null : () => app.refreshAccountDevices(),
        ),
      ),
      for (final device in app.accountDevices)
        SettingsRow(
          title: device.displayName,
          caption:
              '${DeviceIdentity.formatDeviceId(device.deviceId)}  ·  ${device.isOnline ? '在线' : '离线'}',
          icon: CupertinoIcons.desktopcomputer,
          trailing: device.deviceId == app.identity.deviceId
              ? const Text('本机')
              : Row(
                  mainAxisSize: MainAxisSize.min,
                  spacing: 8,
                  children: [
                    if (app.settings.showSidebarDevices &&
                        !app.settings.hiddenSidebarDeviceIds.contains(
                          device.deviceId,
                        ))
                      _button(
                        '查看',
                        () => ShellScope.of(context)
                            .navigate(ShellDestination.peer(device.deviceId)),
                      ),
                    _button(
                      '重命名',
                      () => _run(() async {
                        final name = await showOsmiumTextInput(
                          context,
                          title: '重命名设备',
                          initial: device.displayName,
                          maxLength: 32,
                        );
                        if (name != null &&
                            name.isNotEmpty &&
                            mounted &&
                            !await app.renameRemoteDevice(
                              device.deviceId,
                              name,
                            )) {
                          throw const FormatException('重命名失败');
                        }
                      }),
                    ),
                    _button(
                      '移除',
                      () => _run(() async {
                        if (await showOsmiumConfirm(
                              context,
                              title: '移除「${device.displayName}」？',
                              confirmLabel: '移除',
                              destructive: true,
                            ) &&
                            !await app.removeRemoteDevice(device.deviceId)) {
                          throw const FormatException('移除失败');
                        }
                      }),
                    ),
                  ],
                ),
        ),
    ],
  );

  Widget _historyView() {
    final remote = _tabs.index == 3;
    return FutureBuilder(
      future: _history,
      builder: (context, snap) {
        if (snap.connectionState != ConnectionState.done) {
          return const Center(child: ProgressCircle());
        }
        final result = snap.data;
        final raw = result?.data?['records'];
        final rows = raw is List
            ? raw.whereType<Map<String, dynamic>>()
            : const <Map<String, dynamic>>[];
        return SettingsGroup(
          children: [
            SettingsRow(
              title: result?.ok == true ? '${rows.length} 条记录' : '无法获取记录',
              trailing: _button('刷新', _refreshHistory),
            ),
            for (final row in rows)
              SettingsRow(
                title:
                    (row[remote ? 'peer_device_name' : 'device_name'] ??
                            row[remote ? 'peer_device_id' : 'device_id'] ??
                            '—')
                        .toString(),
                caption: '${row[remote ? 'local_device_name' : 'ip'] ?? ''}',
                trailing: Text(
                  (DateTime.tryParse(
                        '${row[remote ? 'started_at' : 'created_at']}',
                      )?.toLocal().toString().split('.').first ??
                      '—'),
                  style: const TextStyle(fontFeatures: OsmiumMacTheme.tabular),
                ),
              ),
          ],
        );
      },
    );
  }
}
