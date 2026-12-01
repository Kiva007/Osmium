import 'package:flutter/material.dart';

import '../../services/update/android_update_service.dart';

/// Returns true when the user chose to download the APK.
Future<bool> showAndroidUpdateDialog(
  BuildContext context,
  AndroidUpdate update,
) async {
  final result = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text('Osmium ${update.version} 已发布'),
      content: Text(update.notes.isEmpty ? '有新版本可用。' : update.notes),
      scrollable: true,
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('关闭'),
        ),
        if (update.apkUri != null)
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('下载 APK'),
          ),
      ],
    ),
  );
  return result == true && update.apkUri != null;
}
