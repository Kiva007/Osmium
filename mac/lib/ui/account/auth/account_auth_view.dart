import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:macos_ui/macos_ui.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../../../core/models/account_models.dart';
import '../../../services/account/account_service.dart';
import '../../../state/app_controller.dart';
import '../../session/captcha_webview_page.dart';
import '../../theme/osmium_mac_theme.dart';
import '../../widgets/osmium_card.dart';
import '../../widgets/osmium_dialogs.dart';

enum _Mode { password, qr, key, register, reset }

class AccountAuthView extends ConsumerStatefulWidget {
  const AccountAuthView({super.key});

  @override
  ConsumerState<AccountAuthView> createState() => _AccountAuthState();
}

class _AccountAuthState extends ConsumerState<AccountAuthView> {
  static const _labels = ['登录', '扫码登录', '登录密钥', '注册', '重置密码'];
  final _email = TextEditingController();
  final _name = TextEditingController();
  final _code = TextEditingController();
  final _password = TextEditingController();
  final _confirm = TextEditingController();
  late final AccountService _service = ref.read(accountServiceProvider);
  late Future<AccountApiResult<OAuthProvidersData>> _providers;
  _Mode? _mode;
  String? _twoFa;
  bool _sentCode = false;
  bool _busy = false;
  String? _message;
  String _recoveryToken = '';
  String _recoveryChannel = 'primary';
  Map<String, dynamic>? _qr;
  String _qrState = '';
  DateTime? _qrDeadline;
  OAuthStartData? _oauth;

  @override
  void initState() {
    super.initState();
    _providers = _service.fetchOAuthProviders();
  }

  void _stopQr() {
    final qr = _qr;
    _qr = null;
    if (qr != null && _qrState != 'confirmed') {
      unawaited(
        _service.cancelDesktopQr(
          qr['qr_id'] as String,
          qr['poll_secret'] as String,
        ),
      );
    }
  }

  void _stopOAuth() {
    final oauth = _oauth;
    _oauth = null;
    if (oauth != null) {
      unawaited(
        _service.cancelOAuthLogin(
          state: oauth.state,
          pollSecret: oauth.pollSecret,
        ),
      );
    }
  }

  @override
  void dispose() {
    _stopQr();
    _stopOAuth();
    for (final field in [_email, _name, _code, _password, _confirm]) {
      field.dispose();
    }
    super.dispose();
  }

  void _select(_Mode? mode) {
    _stopQr();
    setState(() {
      _mode = mode;
      _twoFa = _message = null;
      _sentCode = false;
      _recoveryToken = '';
      _password.clear();
      _confirm.clear();
      _code.clear();
    });
    if (mode == _Mode.qr) unawaited(_run(_beginQr));
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _message = null;
    });
    try {
      await action();
    } on FormatException catch (e) {
      if (mounted) _message = e.message;
    } catch (_) {
      if (mounted) _message = '操作失败，请重试';
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  String _failure(AccountApiResult<dynamic> result) =>
      result.httpStatusCode == 0
      ? '无法连接账户服务'
      : result.message.isEmpty
      ? '操作失败，请重试'
      : result.message;

  Future<Map<String, dynamic>?> _captcha(AccountChallengeInfo challenge) =>
      Navigator.of(context).push<Map<String, dynamic>>(
        CupertinoPageRoute(
          builder: (_) => CaptchaWebViewPage(
            challenge: challenge,
            accountService: _service,
          ),
        ),
      );

  Future<void> _finish(AccountApiResult<AccountSessionData> result) async {
    if (!mounted || result.ok) return;
    var token = result.twoFaToken;
    if (result.needsCaptcha) {
      final verified = await _captcha(result.challenge!);
      if (!mounted || verified == null || _service.isLoggedIn) return;
      token = verified['two_fa_token']?.toString() ?? '';
    }
    if (token.isEmpty) throw FormatException(_failure(result));
    _twoFa = token;
    _code.clear();
    _password.clear();
  }

  Future<bool> _verified(AccountApiResult<dynamic> result) async {
    if (!mounted) return false;
    if (result.needsCaptcha) {
      return await _captcha(result.challenge!) != null && mounted;
    }
    if (!result.ok) throw FormatException(_failure(result));
    return true;
  }

  Future<void> _sendCode() async {
    var email = _email.text.trim();
    if (!email.contains('@')) throw const FormatException('请输入邮箱');
    if (_mode == _Mode.reset && _recoveryToken.isEmpty) {
      final result = await _service.lookupAccountRecovery(email);
      if (!mounted) return;
      final recovery = result.data;
      if (!result.ok || recovery == null || recovery.channels.isEmpty) {
        throw FormatException(_failure(result));
      }
      final primary = recovery.channels.where((c) => !c.isRecovery).firstOrNull;
      final channel = primary ?? recovery.channels.first;
      if (channel.isRecovery) {
        final address = await showOsmiumTextInput(
          context,
          title: '确认恢复邮箱',
          placeholder: channel.masked,
        );
        if (!mounted || address == null) return;
        if (!address.contains('@')) throw const FormatException('请输入恢复邮箱');
        _email.text = email = address;
      }
      _recoveryChannel = channel.channel;
      _recoveryToken = recovery.recoveryToken;
    }
    final result = _mode == _Mode.register
        ? await _service.startRegisterSendCode(email)
        : await _service.startResetPasswordSendCode(
            recoveryToken: _recoveryToken,
            channel: _recoveryChannel,
            confirmEmail: email,
          );
    if (await _verified(result)) {
      _sentCode = true;
      _message = '验证码已发送';
    }
  }

  Future<void> _submit() => _run(() async {
    final identity = ref.read(appControllerProvider).identity;
    final mode = _mode;
    final code = _code.text.trim();
    if (_twoFa != null) {
      if (code.isEmpty) throw const FormatException('请输入两步验证码');
      await _finish(
        await _service.verifyTwoFaLogin(twoFaToken: _twoFa!, code: code),
      );
      return;
    }
    if (mode == _Mode.key) {
      if (_password.text.trim().isEmpty) throw const FormatException('请输入登录密钥');
      await _finish(
        await _service.loginWithKey(
          loginKey: _password.text,
          identity: identity,
        ),
      );
      return;
    }
    final email = _email.text.trim();
    if (!email.contains('@')) throw const FormatException('请输入邮箱');
    if (mode == _Mode.password) {
      if (_password.text.isEmpty) throw const FormatException('请输入密码');
      await _finish(
        await _service.startLogin(
          email: email,
          password: _password.text,
          identity: identity,
        ),
      );
      return;
    }
    if (mode != _Mode.register && mode != _Mode.reset) return;
    if (!_sentCode) {
      await _sendCode();
      return;
    }
    if (code.isEmpty) throw const FormatException('请输入邮箱验证码');
    if (_password.text.isEmpty || _password.text != _confirm.text) {
      throw const FormatException('两次密码输入不一致');
    }
    if (mode == _Mode.register) {
      await _finish(
        await _service.completeRegister(
          email: email,
          password: _password.text,
          code: code,
          username: _name.text.trim(),
          identity: identity,
        ),
      );
    } else {
      final result = await _service.confirmResetPassword(
        recoveryToken: _recoveryToken,
        channel: _recoveryChannel,
        confirmEmail: email,
        code: code,
        newPassword: _password.text,
      );
      if (await _verified(result)) {
        _select(_Mode.password);
        _message = '密码已重置';
      }
    }
  });

  Future<void> _beginQr() async {
    _stopQr();
    _qrState = '';
    final result = await _service.createDesktopQr(
      ref.read(appControllerProvider).identity,
    );
    final data = result.needsCaptcha && mounted
        ? await _captcha(result.challenge!)
        : result.data;
    if (data == null) {
      if (result.needsCaptcha) return;
      throw FormatException(_failure(result));
    }
    if (const [
      'qr_id',
      'poll_secret',
      'qr_url',
      'poll_url',
    ].any((key) => data[key] is! String || (data[key] as String).isEmpty)) {
      throw const FormatException('无法生成二维码');
    }
    if (!mounted) {
      unawaited(
        _service.cancelDesktopQr(
          data['qr_id'] as String,
          data['poll_secret'] as String,
        ),
      );
      return;
    }
    final expiresAt = (data['expires_at'] as num?)?.toInt() ?? 0;
    final seconds = (data['expires_in'] as num?)?.toInt().clamp(30, 600) ?? 120;
    _qrDeadline = expiresAt > 0
        ? DateTime.fromMillisecondsSinceEpoch(expiresAt)
        : DateTime.now().add(Duration(seconds: seconds));
    _qr = data;
    _qrState = 'pending';
    unawaited(
      _pollQr(
        data,
        Duration(
          milliseconds:
              (data['poll_interval_ms'] as num?)?.toInt().clamp(1000, 5000) ??
              1500,
        ),
      ),
    );
  }

  Future<void> _pollQr(Map<String, dynamic> qr, Duration interval) async {
    try {
      while (mounted && _qr == qr) {
        await Future<void>.delayed(interval);
        if (!mounted || _qr != qr) return;
        if (!DateTime.now().isBefore(_qrDeadline!)) {
          setState(() => _qrState = 'expired');
          return;
        }
        setState(() {});
        final result = await _service.pollDesktopQr(
          qr['poll_url'] as String,
          qr['poll_secret'] as String,
        );
        if (!mounted || _qr != qr) return;
        if (result.isPending || result.httpStatusCode == 0) continue;
        final data = result.data;
        if (!result.ok || data == null) throw FormatException(_failure(result));
        final status = data['state']?.toString() ?? 'pending';
        setState(() => _qrState = status);
        if (status == 'confirmed') {
          final session = data['session'];
          if (session is! Map<String, dynamic>) {
            throw const FormatException('登录凭证缺失');
          }
          await _service.adoptDesktopQrSession(session);
          return;
        }
        if (status == 'expired' || status == 'cancelled') return;
      }
    } catch (_) {
      if (mounted && _qr == qr) setState(() => _message = '扫码登录失败，请刷新二维码');
    }
  }

  Future<void> _oauthLogin(String provider) => _run(() async {
    final bridge = ref.read(platformBridgeProvider);
    final start = await _service.startOAuthLogin(
      provider: provider,
      identity: ref.read(appControllerProvider).identity,
    );
    final oauth = start.data;
    if (!start.ok || oauth == null) throw FormatException(_failure(start));
    if (!mounted) {
      await _service.cancelOAuthLogin(
        state: oauth.state,
        pollSecret: oauth.pollSecret,
      );
      return;
    }
    setState(() => _oauth = oauth);
    try {
      if (!await bridge.openExternalUrl(oauth.authorizeUrl)) {
        throw const FormatException('无法打开浏览器');
      }
      final until = DateTime.now().add(
        Duration(seconds: oauth.expiresIn.clamp(15, 600)),
      );
      while (mounted && _oauth == oauth && DateTime.now().isBefore(until)) {
        await Future<void>.delayed(
          Duration(milliseconds: oauth.pollIntervalMs.clamp(1000, 5000)),
        );
        if (!mounted || _oauth != oauth) return;
        final result = await _service.pollOAuthStatus(
          pollUrl: oauth.pollUrl,
          pollSecret: oauth.pollSecret,
        );
        if (!mounted || _oauth != oauth || _service.isLoggedIn) return;
        final token = result.data?.twoFaToken ?? '';
        if (token.isNotEmpty) {
          _mode = _Mode.password;
          _twoFa = token;
          return;
        }
        if (result.data?.state == 'pending' ||
            result.isPending ||
            result.httpStatusCode == 0) {
          continue;
        }
        throw FormatException(_failure(result));
      }
      if (mounted && _oauth == oauth) throw const FormatException('授权已过期');
    } finally {
      if (_oauth == oauth) {
        if (_service.isLoggedIn || _twoFa != null) {
          _oauth = null;
        } else {
          _stopOAuth();
        }
      }
    }
  });

  Widget _button(
    String label,
    VoidCallback? action, {
    bool secondary = false,
  }) => OsmiumButton(
    controlSize: ControlSize.large,
    onPressed: _busy ? null : action,
    secondary: secondary,
    child: Text(label),
  );

  Widget _field(
    TextEditingController text,
    String placeholder, {
    bool secret = false,
  }) => MacosTextField(
    controller: text,
    placeholder: placeholder,
    obscureText: secret,
    onSubmitted: (_) => _submit(),
  );

  @override
  Widget build(BuildContext context) {
    final ready = ref.watch(
      appControllerProvider.select((app) => app.initialized),
    );
    final mode = _mode;
    return SingleChildScrollView(
      padding: OsmiumMacTheme.pagePadding,
      child: Align(
        alignment: Alignment.topCenter,
        child: SizedBox(
          width: 475,
          child: OsmiumCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 12,
              children: [
                if (mode == null) ...[
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      for (final m in _Mode.values)
                        _button(
                          _labels[m.index],
                          ready ? () => _select(m) : null,
                          secondary: m != _Mode.password,
                        ),
                    ],
                  ),
                  FutureBuilder(
                    future: _providers,
                    builder: (_, snapshot) {
                      final result = snapshot.data;
                      final p = result?.data;
                      if (result?.ok == false) {
                        return SettingsRow(
                          title: '账户服务暂不可用',
                          trailing: _button(
                            '重试',
                            () => setState(
                              () => _providers = _service.fetchOAuthProviders(),
                            ),
                            secondary: true,
                          ),
                        );
                      }
                      return Wrap(
                        spacing: 8,
                        children: [
                          if (p?.google == true)
                            _button(
                              'Google',
                              ready ? () => _oauthLogin('google') : null,
                              secondary: true,
                            ),
                          if (p?.qq == true)
                            _button(
                              'QQ',
                              ready ? () => _oauthLogin('qq') : null,
                              secondary: true,
                            ),
                          if (p?.wechat == true)
                            _button(
                              '微信',
                              ready ? () => _oauthLogin('wechat') : null,
                              secondary: true,
                            ),
                        ],
                      );
                    },
                  ),
                  if (_oauth != null)
                    SettingsRow(
                      title: '等待浏览器授权',
                      trailing: OsmiumButton(
                        controlSize: ControlSize.regular,
                        onPressed: () => setState(_stopOAuth),
                        child: const Text('取消'),
                      ),
                    ),
                ] else ...[
                  Text(
                    _twoFa != null ? '两步验证' : _labels[mode.index],
                    style: MacosTheme.of(context).typography.title2,
                  ),
                  if (_twoFa != null)
                    _field(_code, '两步验证码')
                  else if (mode == _Mode.qr) ...[
                    if (_qr != null && _qrState == 'pending')
                      Center(
                        child: ColoredBox(
                          color: const Color(0xFFFFFFFF),
                          child: QrImageView(
                            data: _qr!['qr_url'] as String,
                            size: 222,
                          ),
                        ),
                      ),
                    if (_qr != null)
                      Center(
                        child: Text(
                          switch (_qrState) {
                            'pending' =>
                              '请扫码  ·  ${_qrDeadline!.difference(DateTime.now()).inSeconds.clamp(0, 600)} 秒',
                            'scanned' || 'awaiting_confirm' => '请在手机上确认',
                            'expired' => '二维码已过期',
                            'cancelled' => '扫码已取消',
                            _ => '正在登录…',
                          },
                          style: const TextStyle(
                            fontFeatures: OsmiumMacTheme.tabular,
                          ),
                        ),
                      ),
                  ] else if (mode == _Mode.key)
                    _field(_password, '登录密钥', secret: true)
                  else ...[
                    if (_sentCode) Text(_email.text) else _field(_email, '邮箱'),
                    if (mode == _Mode.register && !_sentCode)
                      _field(_name, '用户名'),
                    if (mode == _Mode.password)
                      _field(_password, '密码', secret: true),
                    if (_sentCode) ...[
                      _field(_code, '邮箱验证码'),
                      _field(_password, '新密码', secret: true),
                      _field(_confirm, '确认密码', secret: true),
                      Align(
                        alignment: Alignment.centerLeft,
                        child: _button(
                          '重发验证码',
                          () => _run(_sendCode),
                          secondary: true,
                        ),
                      ),
                    ],
                  ],
                  Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    spacing: 8,
                    children: [
                      _button('返回', () => _select(null), secondary: true),
                      if (mode == _Mode.qr)
                        _button('刷新二维码', () => _run(_beginQr))
                      else
                        _button(
                          _twoFa != null
                              ? '验证'
                              : mode.index < 3
                              ? '登录'
                              : _sentCode
                              ? '确认'
                              : '发送验证码',
                          _submit,
                        ),
                    ],
                  ),
                ],
                if (_message != null)
                  Text(
                    _message!,
                    style: TextStyle(
                      color: OsmiumMacTheme.secondaryText(context),
                    ),
                  ),
                if (_busy) const Center(child: ProgressCircle()),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
