import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../../core/models/account_models.dart';

class SecureStorageService {
  static const _kAccountSessionKey = 'osmium_account_session_v1';
  static const _kFixedAccessCodeKey = 'osmium_fixed_access_code_v1';
  static const _kTemporaryCodeKey = 'osmium_temporary_code_v1';

  final FlutterSecureStorage _storage = const FlutterSecureStorage(
    aOptions: AndroidOptions(encryptedSharedPreferences: true),
    // The data-protection keychain needs keychain-access-groups, which an
    // ad-hoc signature cannot carry; the login keychain still encrypts.
    mOptions: MacOsOptions(useDataProtectionKeyChain: false),
  );

  Future<AccountSessionData?> loadAccountSession() async {
    try {
      final raw = await _storage.read(key: _kAccountSessionKey);
      if (raw == null || raw.isEmpty) return null;
      final map = jsonDecode(raw) as Map<String, dynamic>;
      return AccountSessionData.fromStoredJson(map);
    } catch (_) {
      return null;
    }
  }

  Future<void> saveAccountSession(AccountSessionData session) async {
    await _storage.write(
      key: _kAccountSessionKey,
      value: jsonEncode(session.toJson()),
    );
  }

  Future<void> clearAccountSession() async {
    await _storage.delete(key: _kAccountSessionKey);
  }

  Future<String> loadTemporaryCode() async {
    try {
      return await _storage.read(key: _kTemporaryCodeKey) ?? '';
    } catch (_) {
      return '';
    }
  }

  Future<void> saveTemporaryCode(String code) =>
      _storage.write(key: _kTemporaryCodeKey, value: code);

  Future<String> loadFixedAccessCode() async {
    try {
      return await _storage.read(key: _kFixedAccessCodeKey) ?? '';
    } catch (_) {
      return '';
    }
  }

  Future<void> saveFixedAccessCode(String code) => code.isEmpty
      ? _storage.delete(key: _kFixedAccessCodeKey)
      : _storage.write(key: _kFixedAccessCodeKey, value: code);
}
