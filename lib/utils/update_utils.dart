import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';
import '../services/update_notifier.dart';
import '../services/update_service.dart';
import '../l10n/app_localizations.dart';
import '../config.dart';
import 'platform_adapter.dart';

const MethodChannel _installerChannel = MethodChannel(
  'ee.nekoko.shizuku_installer',
);

Future<void> showUpdateDialog(BuildContext context, UpdateInfo update) async {
  final l10n = AppLocalizations.of(context)!;
  var downloading = false;

  await showDialog(
    context: context,
    barrierDismissible: true,
    builder: (dialogContext) => StatefulBuilder(
      builder: (dialogContext, setDialogState) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
        title: Row(
          children: [
            Icon(
              Icons.system_update_rounded,
              color: Theme.of(dialogContext).primaryColor,
            ),
            const SizedBox(width: 12),
            Text(l10n.updateAvailable),
          ],
        ),
        content: SingleChildScrollView(
          child: ListBody(
            children: [
              Text(
                l10n.updateAvailableSubtitle(
                  AppConfig.appName,
                  update.version,
                  update.build.toString(),
                ),
                style: const TextStyle(height: 1.5),
              ),
              if (update.changelog != null && update.changelog!.isNotEmpty) ...[
                const SizedBox(height: 20),
                Text(
                  l10n.changelog,
                  style: const TextStyle(
                    fontWeight: FontWeight.bold,
                    fontSize: 13,
                  ),
                ),
                const SizedBox(height: 8),
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: Theme.of(
                      dialogContext,
                    ).colorScheme.surfaceContainerHighest.withValues(alpha: 0.3),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Text(
                    update.changelog!,
                    style: TextStyle(
                      fontSize: 13,
                      color: Theme.of(dialogContext).colorScheme.onSurfaceVariant,
                      height: 1.4,
                    ),
                  ),
                ),
              ],
              if (update.sha256 != null && update.sha256!.isNotEmpty) ...[
                const SizedBox(height: 12),
                SelectableText(
                  'SHA-256: ${update.sha256}',
                  style: TextStyle(
                    fontSize: 11,
                    fontFamily: 'monospace',
                    color: Theme.of(dialogContext).colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: downloading
                ? null
                : () {
                    // "Later" is a dismissal: this version must not be offered
                    // again until a newer one shows up.
                    unawaited(UpdateNotifier.markDismissed(update));
                    Navigator.pop(dialogContext);
                  },
            child: Text(l10n.later),
          ),
          ElevatedButton(
            onPressed: downloading
                ? null
                : () async {
                    final downloadUrl = update.downloadUrl;
                    final expectedSha256 = update.sha256;
                    if (PlatformX.isAndroid) {
                      if (expectedSha256 == null ||
                          !RegExp(r'^[a-fA-F0-9]{64}$').hasMatch(expectedSha256) ||
                          downloadUrl == null ||
                          downloadUrl.isEmpty ||
                          !UpdateService.isTrustedUpdateUrl(
                            downloadUrl,
                            forAndroidApk: true,
                          )) {
                        ScaffoldMessenger.of(dialogContext).showSnackBar(
                          const SnackBar(
                            content: Text(
                              '更新源缺少有效的 SHA-256 校验摘要或下载地址不受信任，已拒绝安装',
                            ),
                          ),
                        );
                        return;
                      }
                      setDialogState(() => downloading = true);
                      try {
                        final args = <String, Object?>{
                          'downloadUrl': downloadUrl,
                          'sha256': expectedSha256.toLowerCase(),
                          'feedUrl':
                              update.sourceFeedUrl ?? UpdateService.configUrl,
                          if (update.fallbackDownloadUrl != null &&
                              update.fallbackDownloadUrl!.isNotEmpty) ...{
                            'fallbackDownloadUrl': update.fallbackDownloadUrl,
                            'fallbackFeedUrl':
                                update.fallbackFeedUrl ??
                                UpdateService.fallbackGithubFeedUrl,
                          },
                        };
                        final outcome = await _installerChannel
                            .invokeMethod<String>('installAppUpdate', args);
                        if (!dialogContext.mounted) return;
                        if (outcome == 'settings_opened') {
                          setDialogState(() => downloading = false);
                          ScaffoldMessenger.of(dialogContext).showSnackBar(
                            const SnackBar(
                              content: Text('请先开启「允许安装未知应用」权限后再次点击更新'),
                            ),
                          );
                          return;
                        }
                        Navigator.pop(dialogContext);
                        return;
                      } on PlatformException catch (e) {
                        if (!dialogContext.mounted) return;
                        setDialogState(() => downloading = false);
                        ScaffoldMessenger.of(dialogContext).showSnackBar(
                          SnackBar(
                            content: Text(
                              '更新包校验或下载失败（${e.code}），已拒绝安装未通过校验的安装包',
                            ),
                          ),
                        );
                        return;
                      }
                    }

                    final candidate = update.downloadUrl ?? update.url;
                    final targetUrl = UpdateService.isTrustedUpdateUrl(candidate)
                        ? candidate
                        : (UpdateService.isTrustedUpdateUrl(update.url)
                              ? update.url
                              : '');
                    final uri = Uri.tryParse(targetUrl);
                    if (uri != null &&
                        UpdateService.isTrustedUpdateUrl(targetUrl)) {
                      await launchUrl(
                        uri,
                        mode: LaunchMode.externalApplication,
                      );
                    }
                    if (dialogContext.mounted) Navigator.pop(dialogContext);
                  },
            style: ElevatedButton.styleFrom(
              backgroundColor: Theme.of(dialogContext).primaryColor,
              foregroundColor: Colors.white,
            ),
            child: downloading
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: Colors.white,
                    ),
                  )
                : Text(l10n.updateAction),
          ),
        ],
      ),
    ),
  );
}
